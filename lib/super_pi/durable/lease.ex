defmodule SuperPi.Durable.Lease do
  @moduledoc """
  The lease of a running task (`R1`, `R23`). It fences a machine that lost its task.

  `TaskEngine.start_task/2` gives a task a random token and an expiry on database time. The
  owner extends the expiry with `TaskEngine.heartbeat/1`. Reconciliation resets the task of an
  owner that is not visible, or whose lease ran out, and clears the token. From then on a
  write that carries the old token matches no row.

  A process that starts a task with `hold: true` keeps the token in its process dictionary,
  one task per conversation. Its later calls on that task (checkpoint, completion, failure,
  heartbeat) and its `Storage.append_entry!/4` calls on that conversation are conditional on
  the token (`WHERE id = ? AND lease = ?`). When no row matches, the process is fenced: it
  emits `[:super_pi, :task, :fenced]` and exits with reason `:fenced`. A process that holds no
  lease is not fenced, so tests and tools can still act on a task from outside.

  The telemetry event has measurement `%{count: 1}` and metadata `:task_id`,
  `:conversation_id`, `:node` and `:source` (`:task`, `:entry` or `:heartbeat`).

  ## Configuration

  `config :super_pi, :task_lease_ms` (default `30_000`) is the lease length. The owner
  heartbeats every third of it. Expiry is compared on database time (`SuperPi.Repo.db_now_ms/0`),
  so clock drift between nodes does not matter.
  """

  require Logger

  @key :super_pi_task_leases
  @default_ttl_ms 30_000

  @doc "The lease length in milliseconds."
  @spec ttl_ms() :: pos_integer()
  def ttl_ms, do: Application.get_env(:super_pi, :task_lease_ms, @default_ttl_ms)

  @doc "The time between two heartbeats of a lease owner: a third of the lease length."
  @spec heartbeat_interval_ms() :: pos_integer()
  def heartbeat_interval_ms, do: max(div(ttl_ms(), 3), 1)

  @doc "A new random lease token."
  @spec new_token() :: String.t()
  def new_token, do: Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)

  @doc "Makes the calling process the holder of the lease of `task_id`, for its conversation."
  @spec hold(integer(), integer(), String.t()) :: :ok
  def hold(conversation_id, task_id, token) do
    Process.put(@key, Map.put(leases(), conversation_id, {task_id, token}))
    :ok
  end

  @doc "The token that the calling process holds for `task_id`, or `nil`."
  @spec held(integer()) :: String.t() | nil
  def held(task_id) do
    Enum.find_value(leases(), fn
      {_conversation_id, {^task_id, token}} -> token
      _other -> nil
    end)
  end

  @doc "The `{task_id, token}` that the calling process holds for the conversation, or `nil`."
  @spec current(integer()) :: {integer(), String.t()} | nil
  def current(conversation_id), do: Map.get(leases(), conversation_id)

  @doc "The calling process stops holding the lease of `task_id`."
  @spec release(integer()) :: :ok
  def release(task_id) do
    Process.put(@key, Map.reject(leases(), fn {_c, {id, _token}} -> id == task_id end))
    :ok
  end

  @doc "The calling process stops holding any lease of the conversation."
  @spec release_conversation(integer()) :: :ok
  def release_conversation(conversation_id) do
    Process.put(@key, Map.delete(leases(), conversation_id))
    :ok
  end

  @doc """
  Reports a lost lease and exits the calling process with reason `:fenced`. `source` is
  `:task`, `:entry` or `:heartbeat`.
  """
  @spec fenced!(integer(), :task | :entry | :heartbeat) :: no_return()
  def fenced!(task_id, source) do
    conversation_id =
      Enum.find_value(leases(), fn
        {conversation_id, {^task_id, _token}} -> conversation_id
        _other -> nil
      end)

    :telemetry.execute([:super_pi, :task, :fenced], %{count: 1}, %{
      task_id: task_id,
      conversation_id: conversation_id,
      node: node(),
      source: source
    })

    Logger.warning(
      "[Lease] task #{task_id} was taken over; this machine stops (fenced on #{source})"
    )

    release(task_id)
    exit(:fenced)
  end

  defp leases, do: Process.get(@key, %{})
end
