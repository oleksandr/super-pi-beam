# Compiled only for tests, or when the host app sets `config :super_pi, :testing, true`.
if Mix.env() == :test or Application.compile_env(:super_pi, :testing, false) do
  defmodule SuperPi.Testing.Clock do
    @moduledoc """
    A virtual clock for tests. Enable it with `config :super_pi, :clock, SuperPi.Testing.Clock`
    (done in `config/test.exs`).

    A test starts its own clock with `start/1`. Time then moves only through `advance/1`, and
    `SuperPi.Clock.send_after/3` timers fire when virtual time passes their deadline:

        setup do
          {:ok, _clock} = SuperPi.Testing.Clock.start(utc: ~U[2026-03-08 06:00:00Z])
          :ok
        end

        test "a timer fires" do
          SuperPi.Clock.send_after(self(), :tick, 60_000)
          refute_received :tick
          SuperPi.Testing.Clock.advance(60_000)
          assert_received :tick
        end

    ## Scope

    A clock belongs to the test process that started it. A process reads that clock when it is the
    owner, or when the owner appears in its `$callers` (`Task`) or `$ancestors` (`start_link`).
    Any other process, such as one under a supervisor, needs `allow/2`. A process with no virtual
    clock gets the real clock, so tests that never call `start/1` are not affected. Clocks of
    different tests never share state, so tests that use them can run with `async: true`.

    The clock stops when its owner exits. A virtual clock does not reach other nodes.
    """

    @behaviour SuperPi.Clock

    use GenServer

    @table __MODULE__

    @type clock :: pid()

    @doc """
    Starts a virtual clock owned by the calling process.

    Options: `:utc` is the initial wall time (default: the real time now). Monotonic time starts
    at 0. Call `start/1` from the test process, in `setup` or the test body.
    """
    @spec start(keyword()) :: {:ok, clock()}
    def start(opts \\ []) do
      ensure_table()
      GenServer.start(__MODULE__, {self(), opts})
    end

    @doc """
    Moves virtual time forward by `ms` and fires every due timer, earliest first.

    The messages are sent when this function returns. It raises if the caller has no virtual clock.
    """
    @spec advance(non_neg_integer()) :: :ok
    def advance(ms) when is_integer(ms) and ms >= 0, do: GenServer.call(fetch!(), {:advance, ms})

    @doc """
    Sets the wall time without moving monotonic time or firing timers, like a clock adjustment.
    """
    @spec set_utc(DateTime.t()) :: :ok
    def set_utc(%DateTime{} = utc), do: GenServer.call(fetch!(), {:set_utc, utc})

    @doc "The number of timers that have not fired yet."
    @spec pending_timers() :: non_neg_integer()
    def pending_timers, do: GenServer.call(fetch!(), :pending_timers)

    @doc """
    Lets `pid` read the clock of the calling process, for example a supervised process that is
    neither a caller nor a descendant of the test.
    """
    @spec allow(pid()) :: :ok
    def allow(pid) when is_pid(pid) do
      :ets.insert(@table, {pid, fetch!()})
      :ok
    end

    @impl SuperPi.Clock
    def utc_now, do: call(:utc_now, &SuperPi.Clock.System.utc_now/0)

    @impl SuperPi.Clock
    def system_ms, do: call(:system_ms, &SuperPi.Clock.System.system_ms/0)

    @impl SuperPi.Clock
    def monotonic_ms, do: call(:monotonic_ms, &SuperPi.Clock.System.monotonic_ms/0)

    @impl SuperPi.Clock
    def monotonic_native do
      call(:monotonic_native, &SuperPi.Clock.System.monotonic_native/0)
    end

    @impl SuperPi.Clock
    def send_after(dest, message, delay_ms) do
      call({:send_after, dest, message, delay_ms}, fn ->
        SuperPi.Clock.System.send_after(dest, message, delay_ms)
      end)
    end

    # Server

    @impl GenServer
    def init({owner, opts}) do
      utc = Keyword.get_lazy(opts, :utc, &SuperPi.Clock.System.utc_now/0)
      Process.monitor(owner)
      :ets.insert(@table, {owner, self()})

      {:ok, %{utc_us: DateTime.to_unix(utc, :microsecond), mono_ms: 0, timers: [], seq: 0}}
    end

    @impl GenServer
    def handle_call(:utc_now, _from, state) do
      {:reply, DateTime.from_unix!(state.utc_us, :microsecond), state}
    end

    def handle_call(:system_ms, _from, state) do
      {:reply, Integer.floor_div(state.utc_us, 1_000), state}
    end

    def handle_call(:monotonic_ms, _from, state), do: {:reply, state.mono_ms, state}

    def handle_call(:monotonic_native, _from, state) do
      {:reply, System.convert_time_unit(state.mono_ms, :millisecond, :native), state}
    end

    def handle_call(:pending_timers, _from, state), do: {:reply, length(state.timers), state}

    def handle_call({:set_utc, utc}, _from, state) do
      {:reply, :ok, %{state | utc_us: DateTime.to_unix(utc, :microsecond)}}
    end

    def handle_call({:send_after, dest, message, delay_ms}, _from, state) do
      ref = make_ref()

      if delay_ms == 0 do
        deliver(dest, message)
        {:reply, ref, state}
      else
        timer = {state.mono_ms + delay_ms, state.seq, dest, message, ref}
        {:reply, ref, %{state | timers: [timer | state.timers], seq: state.seq + 1}}
      end
    end

    def handle_call({:advance, ms}, _from, state) do
      target = state.mono_ms + ms
      {due, later} = Enum.split_with(state.timers, fn {at, _, _, _, _} -> at <= target end)
      Enum.each(Enum.sort(due), fn {_at, _seq, dest, message, _ref} -> deliver(dest, message) end)

      {:reply, :ok, %{state | mono_ms: target, utc_us: state.utc_us + ms * 1_000, timers: later}}
    end

    @impl GenServer
    def handle_info({:DOWN, _ref, :process, _owner, _reason}, state), do: {:stop, :normal, state}

    @impl GenServer
    def terminate(_reason, _state) do
      :ets.select_delete(@table, [{{:_, self()}, [], [true]}])
      :ok
    end

    # A timer for a process that has exited is dropped, like a real timer.
    defp deliver(dest, message) do
      Process.send(dest, message, [:noconnect])
    catch
      :error, :badarg -> :ok
    end

    # Lookup. The table is created on first `start/1`. Until then every read takes the real clock.

    defp call(request, fallback) do
      case current() do
        nil -> fallback.()
        clock -> GenServer.call(clock, request)
      end
    catch
      :exit, _ -> fallback.()
    end

    defp fetch! do
      current() ||
        raise ArgumentError,
              "no virtual clock for #{inspect(self())}; call SuperPi.Testing.Clock.start/1 in the test"
    end

    defp current do
      case :ets.whereis(@table) do
        :undefined ->
          nil

        _table ->
          callers = Process.get(:"$callers", [])
          ancestors = Process.get(:"$ancestors", [])
          Enum.find_value([self() | callers ++ ancestors], &clock_of/1)
      end
    end

    defp clock_of(pid) when is_pid(pid) do
      case :ets.lookup(@table, pid) do
        [{^pid, clock}] -> clock
        [] -> nil
      end
    end

    defp clock_of(name) when is_atom(name) do
      case Process.whereis(name) do
        nil -> nil
        pid -> clock_of(pid)
      end
    end

    defp clock_of(_other), do: nil

    # The table outlives every test, so a separate process owns it. Two tests may race to create it.
    defp ensure_table do
      if :ets.whereis(@table) == :undefined do
        parent = self()
        ref = make_ref()

        spawn(fn ->
          owns_table? =
            try do
              :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
              true
            rescue
              ArgumentError -> false
            end

          send(parent, {ref, :created})
          # The loser of the race exits. The owner stays for the life of the VM.
          if owns_table?, do: Process.sleep(:infinity)
        end)

        receive do
          {^ref, :created} -> :ok
        end
      end

      :ok
    end
  end
end
