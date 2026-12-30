defmodule SuperPi.AI.Providers.OpenAI.Auth do
  @moduledoc false

  use GenServer

  alias SuperPi.Clock

  @cache_table __MODULE__
  @default_timeout_ms 10_000
  @call_timeout_margin_ms 5_000
  @default_cache_ttl_ms 60_000
  @cache_entries_max 256
  @expiry_margin_ms 30_000
  @token_bytes_max 65_536
  @stderr_chars_max 4_096
  @error_output_chars_max 500

  def start_link(_opts), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  @doc false
  def clear_cache do
    GenServer.call(__MODULE__, :clear_cache, 5_000)
  end

  @doc false
  def put_cache_entry(command, token, expires_at_ms, seq) do
    GenServer.call(__MODULE__, {:put_cache_entry, command, token, expires_at_ms, seq}, 5_000)
  end

  def token(command) when is_binary(command) do
    case lookup_cached(command, Clock.monotonic_ms()) do
      {:ok, token} ->
        {:ok, token}

      :miss ->
        # Concurrent callers miss ETS, queue behind the refresh, and share its cached result.
        GenServer.call(__MODULE__, {:token, command}, call_timeout_ms())
    end
  end

  @impl true
  def init(:ok) do
    table = :ets.new(@cache_table, [:named_table, :protected, :set, {:read_concurrency, true}])
    {:ok, %{table: table, seq: 0}}
  end

  @impl true
  def handle_call(:clear_cache, _from, state) do
    :ets.delete_all_objects(state.table)
    {:reply, :ok, %{state | seq: 0}}
  end

  def handle_call({:put_cache_entry, command, token, expires_at_ms, seq}, _from, state) do
    :ets.insert(state.table, {command, token, expires_at_ms, seq})
    {:reply, :ok, state}
  end

  def handle_call({:token, command}, _from, state) do
    case lookup_cached(command, Clock.monotonic_ms()) do
      {:ok, token} ->
        {:reply, {:ok, token}, state}

      :miss ->
        refresh_token(command, state)
    end
  end

  defp refresh_token(command, state) do
    case run_command(command) do
      {:ok, token} ->
        case token_ttl_ms(token) do
          ttl when is_integer(ttl) and ttl > 0 ->
            now = Clock.monotonic_ms()
            next_state = put_cached(state, command, token, now + ttl, now)
            {:reply, {:ok, token}, next_state}

          0 ->
            :ets.delete(state.table, command)
            {:reply, {:ok, token}, state}

          _ ->
            :ets.delete(state.table, command)
            {:reply, {:error, :openai_auth_expired}, state}
        end

      {:error, reason} ->
        :ets.delete(state.table, command)
        {:reply, {:error, reason}, state}
    end
  end

  defp lookup_cached(command, now) do
    case :ets.lookup(@cache_table, command) do
      [{^command, token, expires_at, _seq}] when now < expires_at ->
        {:ok, token}

      _ ->
        :miss
    end
  rescue
    ArgumentError -> :miss
  end

  defp put_cached(%{table: table, seq: seq} = state, command, token, expires_at, now)
       when is_integer(expires_at) and expires_at > now do
    prune_expired(table, now)
    max_entries = cache_entries_max()
    target_before_insert = if :ets.member(table, command), do: max_entries, else: max_entries - 1
    excess = :ets.info(table, :size) - target_before_insert

    if excess > 0 do
      evict_oldest(table, command, excess)
    end

    next_seq = seq + 1
    :ets.insert(table, {command, token, expires_at, next_seq})

    if :ets.info(table, :size) > max_entries do
      raise "openai auth cache exceeded max entries (#{max_entries})"
    end

    %{state | seq: next_seq}
  end

  defp prune_expired(table, now) do
    :ets.select_delete(table, [{{:_, :_, :"$1", :_}, [{:"=<", :"$1", now}], [true]}])
  end

  defp evict_oldest(table, keep_command, count) when is_integer(count) and count > 0 do
    table
    |> :ets.tab2list()
    |> Enum.reject(fn {cmd, _token, _expires_at, _seq} -> cmd == keep_command end)
    |> Enum.sort_by(fn {_cmd, _token, _expires_at, seq} -> seq end)
    |> Enum.take(count)
    |> Enum.each(fn {cmd, _token, _expires_at, _seq} -> :ets.delete(table, cmd) end)
  end

  defp run_command(command) do
    timeout = timeout_ms()

    task =
      Task.Supervisor.async_nolink(SuperPi.ToolTaskSupervisor, fn ->
        try do
          case System.find_executable(command) do
            nil -> {:error, {:openai_auth_failed, :not_found, "Executable not found: #{command}"}}
            executable -> execute(executable, timeout)
          end
        rescue
          error -> {:error, {:openai_auth_failed, :exception, Exception.message(error)}}
        end
      end)

    case Task.yield(task, timeout) do
      {:ok, result} ->
        result

      {:exit, reason} ->
        {:error, {:openai_auth_failed, :exit, inspect(reason)}}

      nil ->
        # Exile owns the subprocess and terminates it when its owner task exits.
        Task.shutdown(task, :brutal_kill)
        {:error, {:openai_auth_timeout, timeout}}
    end
  end

  defp execute(command, timeout) do
    # The stream API supports separate stderr consumption in both its contract and typespec.
    {stdout, stderr, status} =
      Exile.stream([command], input: [], stderr: :consume, exit_timeout: timeout)
      |> Enum.reduce({"", "", nil}, fn
        {:stdout, data}, {stdout, stderr, status} ->
          output = stdout <> IO.iodata_to_binary(data)
          if byte_size(output) > @token_bytes_max, do: throw(:auth_output_limit)
          {output, stderr, status}

        {:stderr, data}, {stdout, stderr, status} ->
          {stdout, String.slice(stderr <> IO.iodata_to_binary(data), 0, @stderr_chars_max),
           status}

        {:exit, {:status, status}}, {stdout, stderr, _} ->
          {stdout, stderr, status}

        {:exit, reason}, {stdout, stderr, _} ->
          {stdout, stderr, reason}
      end)

    token = String.trim(stdout)

    cond do
      status != 0 ->
        output = if String.trim(stderr) == "", do: stdout, else: stderr

        {:error,
         {:openai_auth_failed, status,
          String.slice(String.trim(output), 0, @error_output_chars_max)}}

      token == "" ->
        {:error, {:openai_auth_failed, 0, "command returned an empty token"}}

      true ->
        {:ok, token}
    end
  catch
    :auth_output_limit -> {:error, {:openai_auth_failed, :output_limit, "token exceeds 64 KiB"}}
  end

  defp token_ttl_ms(token) do
    configured_ttl =
      SuperPi.Config.get(:openai_auth_cache_ttl_ms, @default_cache_ttl_ms)

    ttl = if is_integer(configured_ttl) and configured_ttl >= 0, do: configured_ttl, else: 0

    case String.split(token, ".") do
      [_header, payload, _signature] -> jwt_ttl_ms(payload, ttl)
      _ -> ttl
    end
  end

  defp jwt_ttl_ms(payload, ttl) do
    with {:ok, decoded} <- Base.url_decode64(payload, padding: false),
         {:ok, %{"exp" => exp}} when is_integer(exp) <- JSON.decode(decoded) do
      remaining = exp * 1_000 - Clock.system_ms()

      if remaining <= 0,
        do: :expired,
        else: min(ttl, max(0, remaining - @expiry_margin_ms))
    else
      _ -> ttl
    end
  end

  defp timeout_ms do
    case SuperPi.Config.get(:openai_auth_timeout_ms, @default_timeout_ms) do
      n when is_integer(n) and n > 0 -> n
      _ -> @default_timeout_ms
    end
  end

  defp call_timeout_ms, do: timeout_ms() + @call_timeout_margin_ms

  defp cache_entries_max do
    case SuperPi.Config.get(:openai_auth_cache_entries_max, @cache_entries_max) do
      n when is_integer(n) and n > 0 -> n
      _ -> @cache_entries_max
    end
  end
end
