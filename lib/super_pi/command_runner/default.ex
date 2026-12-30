defmodule SuperPi.CommandRunner.Default do
  @moduledoc """
  Runs commands through an Erlang port. Keeps the behaviour the plugins had before the seam:
  stderr merged into the output (unless `stderr: :inherit`) and the whole process tree killed on
  timeout. A watcher process also kills the process tree when the calling process dies before the
  command ends, for example when the machine cancels a hook task. Closing the port alone does not
  stop a command that keeps running.
  """

  @behaviour SuperPi.CommandRunner

  alias SuperPi.Clock

  @default_timeout_ms 600_000

  @impl true
  def run([exe | args], opts) do
    case System.find_executable(exe) do
      nil -> {:error, :enoent}
      path -> open_and_collect(path, args, opts)
    end
  end

  defp open_and_collect(path, args, opts) do
    port = Port.open({:spawn_executable, path}, port_opts(args, opts))
    os_pid = os_pid(port)
    watcher = start_watcher(os_pid)

    # A timer message instead of a clock read: the wait ends on whichever message arrives first. The
    # timer goes through the Clock seam, so a test with a virtual clock controls the timeout too.
    ref = make_ref()
    timer = start_timer(Keyword.get(opts, :timeout, @default_timeout_ms), ref)

    try do
      collect(port, os_pid, ref, "")
    after
      send(watcher, :done)
      if timer, do: Process.cancel_timer(timer)
      flush_timeout(ref)
    end
  rescue
    e in ErlangError -> {:error, e.original}
  end

  # Not linked: it must outlive the caller long enough to kill the command. It ends when the
  # command is over (`:done`) or after it has killed the tree.
  defp start_watcher(os_pid) do
    owner = self()

    spawn(fn ->
      owner_ref = Process.monitor(owner)

      receive do
        :done -> :ok
        {:DOWN, ^owner_ref, :process, _pid, _reason} -> kill_process_tree(os_pid)
      end
    end)
  end

  defp port_opts(args, opts) do
    base = [:binary, :exit_status, :hide, {:args, args}]

    base =
      if Keyword.get(opts, :stderr, :merge) == :merge, do: [:stderr_to_stdout | base], else: base

    base = if cd = opts[:cd], do: [{:cd, cd} | base], else: base

    case opts[:env] do
      [_ | _] = env ->
        [
          {:env, Enum.map(env, fn {k, v} -> {String.to_charlist(k), String.to_charlist(v)} end)}
          | base
        ]

      _ ->
        base
    end
  end

  defp start_timer(:infinity, _ref), do: nil

  defp start_timer(ms, ref) when is_integer(ms),
    do: Clock.send_after(self(), {:cmd_timeout, ref}, ms)

  defp collect(port, os_pid, ref, acc) do
    receive do
      {^port, {:data, data}} ->
        collect(port, os_pid, ref, acc <> data)

      {^port, {:exit_status, status}} ->
        {:ok, %{exit: status, out: acc}}

      {:cmd_timeout, ^ref} ->
        kill_process_tree(os_pid)
        close(port)
        {:error, :timeout}
    end
  end

  defp flush_timeout(ref) do
    receive do
      {:cmd_timeout, ^ref} -> :ok
    after
      0 -> :ok
    end
  end

  defp os_pid(port) do
    case Port.info(port, :os_pid) do
      {:os_pid, pid} -> pid
      _ -> nil
    end
  end

  defp kill_process_tree(nil), do: :ok

  defp kill_process_tree(os_pid) do
    pid = Integer.to_string(os_pid)
    System.cmd("pkill", ["-KILL", "-P", pid], stderr_to_stdout: true)
    System.cmd("kill", ["-KILL", pid], stderr_to_stdout: true)
    :ok
  end

  defp close(port) do
    Port.close(port)
  rescue
    _ -> :ok
  end
end
