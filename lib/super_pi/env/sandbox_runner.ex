defmodule SuperPi.Env.SandboxRunner do
  @moduledoc """
  4-Layer Safe Tool & Process Execution Sandbox (`REQ-SAFE-01`..`REQ-SAFE-03`, `REQ-PBT-05`).

  Guarantees that tool execution NEVER crashes the calling `:gen_statem` conversation process or
  the BEAM VM:
  - **Layer 1 (BEAM Process & Heap Isolation)**: Runs every tool function inside an unlinked
    `Task.Supervisor.async_nolink(SuperPi.ToolTaskSupervisor, ...)` process with a configurable
    `:max_heap_size` flag (`%{size: max_heap_words, kill: true, error_logger: true}`).
    If a tool raises an exception, calls `exit/1`, times out, or exceeds `:max_heap_size`,
    the supervisor catches the `:DOWN` message and returns `{:error, %{type: ..., reason: ...}}`.
  - **Layer 2 (Backpressure OS Process Execution + 4 MiB Spill Files)**: Executes external commands
    with streaming output capture and automatically spills outputs exceeding `4 MiB` (`4_194_304` bytes)
    to temporary files while returning a bounded preview.
  """

  @default_max_heap_words 16_777_216
  @default_timeout_ms 30_000
  @watch_init_timeout_ms 10_000
  @kill_tree_depth_max 32
  @spill_threshold_bytes 4 * 1024 * 1024
  @preview_bytes 16 * 1024

  @doc """
  Runs `fun.()` inside an unlinked supervised task with `:max_heap_size` enforcement and a strict timeout.
  Never raises or crashes the caller.
  """
  @spec run_isolated((-> term()), keyword()) :: {:ok, term()} | {:error, map()}
  def run_isolated(fun, opts \\ []) when is_function(fun, 0) do
    max_heap_words = Keyword.get(opts, :max_heap_words, @default_max_heap_words)
    timeout_ms = Keyword.get(opts, :timeout_ms, @default_timeout_ms)

    task =
      start_owned(fn ->
        Process.flag(:max_heap_size, %{
          size: max_heap_words,
          kill: true,
          error_logger: false
        })

        fun.()
      end)

    case Task.yield(task, timeout_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} ->
        {:ok, result}

      {:exit, :killed} ->
        {:error, %{type: "resource_exhausted", reason: "tool_killed_or_max_heap_exceeded"}}

      {:exit, {exception, _stack}} when is_exception(exception) ->
        {:error, %{type: "tool_exception", reason: Exception.message(exception)}}

      {:exit, reason} ->
        {:error, %{type: "tool_crash", reason: inspect(reason)}}

      nil ->
        {:error, %{type: "tool_timeout", reason: "Timed out after #{timeout_ms}ms"}}
    end
  end

  @doc """
  Starts `fun` as an unlinked task under `SuperPi.ToolTaskSupervisor` that does not outlive its
  caller: a watcher process kills the task when the caller exits. A task that runs an OS command
  sends `{:os_pid, pid}` to the watcher (an arity-1 `fun` gets the watcher pid), and the watcher
  kills that process tree first. The caller receives `{ref, result}` or `{:DOWN, ref, ...}`, as
  with `Task.Supervisor.async_nolink/2`.

  Nested tasks chain: cancelling a conversation kills its tool task, which ends the sandbox task
  under it, which ends the command and its OS processes.
  """
  @spec start_owned((-> term()) | (pid() -> term())) :: Task.t()
  def start_owned(fun) when is_function(fun, 0) or is_function(fun, 1) do
    owner = self()
    watcher = spawn(fn -> watch_owner(Process.monitor(owner), nil, nil) end)

    Task.Supervisor.async_nolink(SuperPi.ToolTaskSupervisor, fn ->
      # The task announces itself, so the watcher knows it even if the caller dies at once.
      send(watcher, {:task, self()})
      if is_function(fun, 1), do: fun.(watcher), else: fun.()
    end)
  end

  defp watch_owner(owner_ref, nil, os_pid) do
    receive do
      {:task, pid} ->
        Process.monitor(pid)
        watch_owner(owner_ref, pid, os_pid)

      {:os_pid, pid} ->
        watch_owner(owner_ref, nil, pid)

      {:DOWN, ^owner_ref, :process, _, _} ->
        kill_process_tree(os_pid)
        kill_owned_task(nil)
    after
      @watch_init_timeout_ms ->
        :ok
    end
  end

  defp watch_owner(owner_ref, task, os_pid) do
    receive do
      {:os_pid, pid} ->
        watch_owner(owner_ref, task, pid)

      {:DOWN, ^owner_ref, :process, _, _} ->
        kill_process_tree(os_pid)
        kill_owned_task(task)

      {:DOWN, _ref, :process, ^task, _} ->
        :ok
    end
  end

  defp kill_owned_task(nil) do
    receive do
      {:task, pid} -> Process.exit(pid, :kill)
    after
      5_000 -> :ok
    end
  end

  defp kill_owned_task(pid), do: Process.exit(pid, :kill)

  @doc """
  Executes an external OS command safely using `Exile` streaming with backpressure and `4 MiB` spill-to-disk
  protection (`REQ-SAFE-02`).
  """
  @spec exec_command(String.t(), list(String.t()), keyword()) ::
          {:ok, %{exit_code: integer(), output: String.t(), spilled_path: String.t() | nil}}
          | {:error, map()}
  def exec_command(cmd, args \\ [], opts \\ []) when is_binary(cmd) and is_list(args) do
    timeout_ms = Keyword.get(opts, :timeout_ms, @default_timeout_ms)
    cd = Keyword.get(opts, :cd, File.cwd!())
    spill_limit = Keyword.get(opts, :spill_threshold_bytes, @spill_threshold_bytes)
    parent = self()

    task =
      start_owned(fn watcher ->
        Process.flag(:max_heap_size, %{
          size: Keyword.get(opts, :max_heap_words, @default_max_heap_words),
          kill: true,
          error_logger: false
        })

        exec_with_spill(cmd, args, cd, spill_limit, [parent, watcher])
      end)

    # On timeout, kill the OS process tree before the task. Once the task dies,
    # Exile kills the shell, its children are reparented to init, and walking
    # `pgrep -P` from the shell no longer finds them.
    outcome =
      case Task.yield(task, timeout_ms) do
        nil ->
          kill_command_tree()
          # Killing the shell ends the command, so the task may still return a result.
          # The run timed out, so discard it.
          Task.shutdown(task, :brutal_kill)
          nil

        reply ->
          reply
      end

    res =
      case outcome do
        {:ok, result} ->
          result

        {:exit, :killed} ->
          {:error, %{type: "resource_exhausted", reason: "tool_killed_or_max_heap_exceeded"}}

        {:exit, {exception, _stack}} when is_exception(exception) ->
          {:error, %{type: "tool_exception", reason: Exception.message(exception)}}

        {:exit, reason} ->
          {:error, %{type: "tool_crash", reason: inspect(reason)}}

        nil ->
          {:error, %{type: "tool_timeout", reason: "Timed out after #{timeout_ms}ms"}}
      end

    case res do
      {:ok, val} -> {:ok, val}
      {:error, err} -> {:error, err}
    end
  end

  defp exec_with_spill(cmd, args, cd, spill_limit, report_to) do
    case System.find_executable(cmd) do
      nil ->
        {:error, %{type: "command_not_found", reason: "Executable not found: #{cmd}"}}

      exec_path ->
        case Exile.Process.start_link([exec_path | args], cd: cd, stderr: :consume) do
          {:ok, proc} ->
            case Exile.Process.os_pid(proc) do
              {:ok, os_pid} when is_integer(os_pid) ->
                Enum.each(report_to, &send(&1, {:os_pid, os_pid}))

              _ ->
                :ok
            end

            acc_init = %{
              bytes: 0,
              chunks: [],
              spilled_path: nil,
              spill_io: nil,
              exit_code: 0
            }

            final = read_process_output(proc, acc_init, spill_limit)

            if final.spill_io do
              File.close(final.spill_io)
            end

            output =
              final.chunks
              |> Enum.reverse()
              |> IO.iodata_to_binary()

            output =
              if final.spilled_path do
                preview_raw = binary_part(output, 0, min(byte_size(output), @preview_bytes))
                preview = safe_utf8_prefix(preview_raw)

                preview <>
                  "\n\n[Output exceeded #{spill_limit} bytes; full output spilled to #{final.spilled_path}]"
              else
                output
              end

            {:ok,
             %{
               exit_code: final.exit_code,
               output: output,
               spilled_path: final.spilled_path
             }}

          {:error, reason} ->
            {:error, %{type: "process_spawn_failed", reason: inspect(reason)}}
        end
    end
  end

  defp read_process_output(proc, acc, spill_limit) do
    case Exile.Process.read_any(proc) do
      {:ok, {:stdout, data}} ->
        new_acc = append_output_chunk(acc, data, spill_limit)
        read_process_output(proc, new_acc, spill_limit)

      {:ok, {:stderr, data}} ->
        new_acc = append_output_chunk(acc, data, spill_limit)
        read_process_output(proc, new_acc, spill_limit)

      :eof ->
        case Exile.Process.await_exit(proc) do
          {:ok, exit_code} ->
            %{acc | exit_code: exit_code}

          {:error, reason} ->
            %{acc | exit_code: parse_exit_status(reason)}
        end

      {:error, reason} ->
        %{acc | exit_code: parse_exit_status(reason)}
    end
  end

  defp parse_exit_status(%{exit_status: s}) when is_integer(s), do: s
  defp parse_exit_status(s) when is_integer(s), do: s
  defp parse_exit_status(_), do: 1

  @spill_bytes_max 64 * 1024 * 1024

  defp append_output_chunk(acc, data, spill_limit) when is_binary(data) do
    new_bytes = acc.bytes + byte_size(data)

    cond do
      acc.spilled_path != nil ->
        if acc.bytes < @spill_bytes_max do
          remaining = @spill_bytes_max - acc.bytes
          chunk = if byte_size(data) > remaining, do: binary_part(data, 0, remaining), else: data
          IO.binwrite(acc.spill_io, chunk)
        end

        %{acc | bytes: new_bytes}

      new_bytes > spill_limit ->
        spill_path =
          Path.join(System.tmp_dir!(), "super_pi_spill_#{SuperPi.Id.unique()}.log")

        File.touch!(spill_path)
        File.chmod!(spill_path, 0o600)
        {:ok, io} = File.open(spill_path, [:write, :binary])

        existing =
          acc.chunks
          |> Enum.reverse()
          |> IO.iodata_to_binary()

        IO.binwrite(io, existing)
        IO.binwrite(io, data)

        %{
          acc
          | bytes: new_bytes,
            spilled_path: spill_path,
            spill_io: io
        }

      true ->
        %{acc | bytes: new_bytes, chunks: [data | acc.chunks]}
    end
  end

  defp safe_utf8_prefix(bin) do
    case :unicode.characters_to_binary(bin, :utf8, :utf8) do
      {:error, valid, _rest} -> valid
      {:incomplete, valid, _rest} -> valid
      valid when is_binary(valid) -> valid
    end
  end

  defp kill_command_tree do
    receive do
      {:os_pid, os_pid} -> kill_process_tree(os_pid)
    after
      0 -> :ok
    end
  end

  defp kill_process_tree(nil), do: :ok

  defp kill_process_tree(os_pid) when is_integer(os_pid) do
    do_kill_process_tree(os_pid, @kill_tree_depth_max, MapSet.new())
    :ok
  end

  defp do_kill_process_tree(_os_pid, depth, visited) when depth <= 0, do: visited

  defp do_kill_process_tree(os_pid, depth, visited) do
    if MapSet.member?(visited, os_pid) do
      visited
    else
      visited = MapSet.put(visited, os_pid)
      pid_str = Integer.to_string(os_pid)

      visited =
        case System.cmd("pgrep", ["-P", pid_str]) do
          {out, 0} ->
            out
            |> String.split("\n", trim: true)
            |> Enum.reduce(visited, fn child_pid, acc ->
              case Integer.parse(child_pid) do
                {c_pid, _} -> do_kill_process_tree(c_pid, depth - 1, acc)
                _ -> acc
              end
            end)

          _ ->
            visited
        end

      System.cmd("kill", ["-KILL", pid_str], stderr_to_stdout: true)
      visited
    end
  end
end
