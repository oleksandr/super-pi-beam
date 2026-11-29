defmodule SuperPi.Conversation.Locator do
  @moduledoc """
  Finds, or starts, the one machine of a conversation. The machine is unique in the whole
  cluster: its name is registered in `Horde.Registry`, so a request that lands on any node reaches
  the same process (a pid on another node works with `Machine.submit/3` and the rest of the API).

  ## Supervision

  `config :super_pi, machine_supervision:`

  - `:horde` (default). `Horde.DynamicSupervisor` places the machine on a node and restarts it on
    another node when its node stops. The machine starts in `:recovering`, finds the task that was
    running, and resumes it.
  - `:local`. The machine runs under the supervisor of the calling node and stays there. If the
    node stops, the name is released and the next request starts the machine on whichever node
    receives it (no automatic resume). Use it when a conversation must stay with the node that
    holds its `local` or `scratch` workspace.

  `restart: :transient` (default) restarts a machine that stops abnormally. `restart: :temporary`
  never restarts it; use that for short-lived helpers such as subagent children.

  A netsplit can briefly allow two machines for one conversation. Horde removes one when the
  nodes reconnect. Task rows carry a lease (`SuperPi.Durable.Lease`): the machine that holds the
  task extends it. When the other side takes the task over, it clears the lease token, and the
  first machine exits with reason `:fenced` at its next task write or entry append. The history
  keeps the entries of the machine that holds the lease.
  """

  require Logger

  alias SuperPi.Conversation.{Machine, RegistryWatch}

  @registry SuperPi.ConversationRegistry
  @start_timeout_ms 5_000

  def registry, do: @registry
  def key(conversation_id), do: {:conversation_machine, conversation_id}

  @doc "The machine pid for the conversation, on any node, or `nil`."
  @spec whereis(term()) :: pid() | nil
  def whereis(conversation_id) do
    case Horde.Registry.lookup(@registry, key(conversation_id)) do
      [{pid, _}] -> pid
      [] -> nil
    end
  end

  @doc "All conversation ids that have a machine, with their pids (the whole cluster)."
  def all do
    @registry
    |> Horde.Registry.select([
      {{{:conversation_machine, :"$1"}, :"$2", :_}, [], [{{:"$1", :"$2"}}]}
    ])
    # The registry removes an entry a moment after its process exits. Skip the dead local ones.
    |> Enum.filter(fn {_id, pid} -> node(pid) != node() or Process.alive?(pid) end)
  end

  @doc """
  Returns `{:ok, pid}` for the conversation's machine, starting it if there is none.
  `machine_opts` are the options of `Machine.start_link/1` (`:extensions`, test hooks).
  Options: `:restart` (default `:transient`), `:supervision` (default from config),
  `:runtime_overrides` (test fakes, see `SuperPi.RuntimeOverrides`; they fill in the options of
  `machine_opts` that are not set).
  """
  @spec ensure_started(term(), keyword(), keyword()) :: {:ok, pid()} | {:error, term()}
  def ensure_started(conversation_id, machine_opts \\ [], opts \\ []) do
    case whereis(conversation_id) do
      pid when is_pid(pid) ->
        {:ok, pid}

      nil ->
        machine_opts =
          SuperPi.RuntimeOverrides.apply_to(machine_opts, Keyword.get(opts, :runtime_overrides))

        start(conversation_id, machine_opts, opts)
    end
  end

  @doc """
  The pid of the conversation's machine, started with `extensions` when none runs. With
  `set_extensions: true` a running machine gets `extensions` too: the gateway resolves the harness
  on every request. The RPC server keeps a running machine's extensions. `opts[:runtime_overrides]`
  goes to `ensure_started/3`.
  """
  def ensure_started!(conversation_id, extensions, opts \\ []) do
    case whereis(conversation_id) do
      pid when is_pid(pid) ->
        if Keyword.get(opts, :set_extensions, false), do: Machine.set_extensions(pid, extensions)
        pid

      nil ->
        {:ok, pid} =
          ensure_started(
            conversation_id,
            [extensions: extensions],
            Keyword.take(opts, [:runtime_overrides])
          )

        pid
    end
  end

  defp start(conversation_id, machine_opts, opts) do
    restart = Keyword.get(opts, :restart, :transient)

    supervision =
      Keyword.get(opts, :supervision) ||
        Application.get_env(:super_pi, :machine_supervision, :horde)

    # The supervisor must not wait for the registry. The wait is in `started/2`, in the caller.
    machine_opts =
      machine_opts
      |> Keyword.put(:conversation_id, conversation_id)
      |> Keyword.put(:await_visible, false)

    spec = %{
      id: {:conversation, conversation_id},
      start: {Machine, :start_link, [machine_opts]},
      restart: restart,
      type: :worker
    }

    result =
      case supervision do
        :local -> DynamicSupervisor.start_child(SuperPi.LocalMachineSupervisor, spec)
        _ -> horde_start_child(spec)
      end

    case result do
      {:ok, pid} ->
        started(conversation_id, pid)

      {:ok, pid, _info} ->
        started(conversation_id, pid)

      {:error, {:already_started, pid}} ->
        {:ok, pid}

      other ->
        Logger.warning(
          "[Locator] could not start the machine of conversation #{inspect(conversation_id)}: #{inspect(other)}"
        )

        other
    end
  end

  # `Machine.start_link/1` registered the name. Wait here, not in the supervisor, until the lookup
  # table shows it, so that a `whereis/1` after `ensure_started/3` finds the machine.
  defp started(conversation_id, pid) do
    _ = RegistryWatch.await_registered(key(conversation_id), pid)
    {:ok, pid}
  end

  # `Horde.DynamicSupervisor.start_child/2` waits for a reply without a deadline. When the node
  # that the supervisor chose has just died, but this node still counts it as a member, the request
  # goes to the dead node and no reply ever comes. Bound the wait. The caller retries, and by
  # then the membership has changed.
  defp horde_start_child(spec) do
    task =
      Task.Supervisor.async_nolink(SuperPi.ToolTaskSupervisor, fn ->
        Horde.DynamicSupervisor.start_child(SuperPi.MachineSupervisor, spec)
      end)

    case Task.yield(task, @start_timeout_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> result
      {:exit, reason} -> {:error, {:start_failed, reason}}
      nil -> {:error, :start_timeout}
    end
  end

  @doc """
  Waits until the conversation has no registered machine. Returns `:ok` or `:timeout`. The wait
  ends on a message from the registry, not on a poll.
  """
  @spec await_gone(term(), non_neg_integer()) :: :ok | :timeout
  def await_gone(conversation_id, timeout_ms \\ 500) do
    RegistryWatch.await_gone(key(conversation_id), timeout: timeout_ms)
  end
end
