defmodule SuperPi.Conversation.Machine do
  @moduledoc """
  Runtime Conversation Turn Coordinator (`:gen_statem` with `[:handle_event_function, :state_enter]`)
  synchronized with durable `Fsmx` tasks (`SuperPi.Durable.TaskEngine`) and the 12-hook
  `SuperPi.Extension` pipeline (`REQ-FSM-01`..`REQ-FSM-06`, `09 - Data Flows and Extension Injection Points.md`).

  ## States
  - `:recovering` — Runs `TaskEngine.reconcile_on_open!/1` on startup and transitions to `:idle`.
  - `:idle` — Accepts `submit/3` (`:queue`, `:steer`, `:write`) and manual `compact/2`.
  - `:handling_input` — Runs `on_input` for a `:queue` or `:steer` submission. Ends in `:idle` or `:preparing_request`.
  - `:preparing_request` — Runs `before_agent_start`, derives context (`Context.derive/1`), runs `before_request` and `before_provider_request`.
  - `:streaming_llm` — Streams or invokes the configured `llm_responder` and normalizes events; handles mid-stream `:steer` preemption.
  - `:executing_tools` — Runs tool calls one at a time: `before_tool`, then `wrap_tool` -> `SandboxRunner` -> `after_tool` in a task, so the machine still answers `cancel`, `steer` and `get_state` while a tool runs. Then `after_tools`. A `:steer` lets the running tool finish and skips the rest of the batch.
  - `:sleeping_backoff` — Pauses turn execution when provider rate-limits/retries occur (`TaskEngine.sleep_until/3`).
  - `:awaiting_children` — A tool result carried the `control` directive `%{"await" => ...}`
    (`delegate_subagent`). The durable task is `waiting` on its child tasks and the machine parks, like
    `:sleeping_backoff`, still answering `cancel`, `get_state` and `compact`. A child that settles wakes
    the task and tells the machine (`{:task_woken, task_id}`, from `TaskEngine`, on any node). A poll
    (`config :super_pi, :await_poll_ms`, default 5 s) covers a lost message. On wake the machine stores
    one user message per child with its summary and goes on at `:preparing_request`. Not a tool result:
    the tool call already has one (the acknowledgement), and a second result for one call id is refused
    by the providers.
  - `:compacting` — Runs `before_compact` or default compaction and records `pi.compaction` with `head_entry_id`.
  - `:settling_run` — Runs `after_run` verification gate; either loops back to `:preparing_request` (`{:continue, prompt}`) or completes the durable `pi.generation` task and returns to `:idle`.

  ## Hooks run outside the machine process
  A hook can block: a shell hook, a `git` command, a disk scan. Every hook except `before_compact`
  runs in an owned, unlinked task (`SandboxRunner.start_owned/1`, like a tool), and the machine
  stays in its state until the task answers. It keeps handling `cancel`, `steer` and `get_state`
  meanwhile. `cancel` kills the task, and with it the OS processes of its commands
  (`SuperPi.CommandRunner.Default`). A hook violation (`Extension.Violation`) or a task that exits
  fails the turn as before. `before_compact` still runs in the machine, inside manual compaction.
  """

  @behaviour :gen_statem

  @steer_skip_text "Tool call skipped: the user steered the conversation."
  @cancel_tool_text "Tool call cancelled by the user."
  @violation_skip_text "Tool call skipped: an extension failed."
  @after_run_continues_max 32
  @turn_steps_max 200
  @steer_messages_max 64
  @deferred_writes_max 64
  @tool_calls_per_turn_max 128
  @stop_timeout_ms 5_000
  @await_timeout_ms_max 3_600_000

  require Logger

  alias SuperPi.Clock
  alias SuperPi.Durable.{Context, DeferredFlusher, Doc, Storage, Submissions, TaskEngine}
  alias SuperPi.Durable.Schemas.Task, as: TaskSchema
  alias SuperPi.Env.SandboxRunner
  alias SuperPi.Event
  alias SuperPi.Extension

  @enforce_keys [:conversation_id]
  defstruct [
    :conversation_id,
    :active_task_id,
    :llm_responder,
    :tool_executor,
    :active_llm_task,
    # Timer of the call deadline (`SuperPi.Clock.send_after/3`) while `active_llm_task` runs.
    :llm_deadline_timer,
    # %{task: Task.t(), call: tool_call} while a tool runs.
    :active_tool,
    # %{task: Task.t(), next: term()} while a hook runs in its task. `next` says what the machine
    # does with the result (`hook_done/3`).
    :active_hook,
    # Retries of the current model call so far. The task state keeps it as "llm_retries".
    retry_count: 0,
    # Bounded counters preventing infinite `:after_run` continuations or tool-call round loops.
    after_run_continues: 0,
    turn_steps: 0,
    extensions: [],
    mcp_started: false,
    pending_tool_calls: [],
    completed_tool_results: [],
    steer_preempted: false,
    # Steer texts, newest first, stored when the running step ends (`flush_steer_messages/1`).
    steer_messages: [],
    # `:write` texts that arrived while a tool call had no result yet, newest first. They are stored
    # once the batch has its results (`flush_deferred_writes/1`).
    deferred_writes: [],
    last_assistant_message: nil,
    reply_from: nil,
    turn_span: nil,
    turn_task_id: nil,
    turn_status: :ok,
    # The `await` directive of the tool batch: %{"task_ids", "policy", "children"}.
    await: nil,
    # Monotonic-free wall-clock deadline (`Clock.system_ms/0`) for `:awaiting_children`.
    await_deadline_ms: nil,
    # A resumed turn of a subagent child has no caller, so the machine stops when the turn ends.
    stop_when_done: false
  ]

  @impl :gen_statem
  def callback_mode, do: [:handle_event_function, :state_enter]

  # A machine that stops mid-turn still ends its turn span, so the span is exported.
  @impl :gen_statem
  def terminate(reason, _state, %__MODULE__{turn_span: span}) when not is_nil(span) do
    SuperPi.Telemetry.turn_stop(span, {:error, {:machine_stopped, reason}})
  end

  def terminate(_reason, _state, _data), do: :ok

  # --- Public Client API ---

  def child_spec(opts) do
    %{
      id: __MODULE__,
      start: {__MODULE__, :start_link, [opts]},
      restart: :temporary,
      type: :worker
    }
  end

  @doc """
  Starts the machine and registers its name in `Horde.Registry`.

  The machine starts unnamed and is registered afterwards. A `:via` name would make the machine
  check its own registration in the lookup table, which the registry updates a moment later. When
  it lost that race it exited with `process_not_registered_via`, and the old code retried with a
  fixed pause inside the supervisor.

  Option `:await_visible` (default `true`) waits until the name is visible to `Locator.whereis/1`.
  The wait is a message from the registry (`SuperPi.Conversation.RegistryWatch`), not a sleep.
  `Locator` passes `false`, so the supervisor never waits, and waits in its caller instead.
  """
  def start_link(opts) do
    conv_id = Keyword.fetch!(opts, :conversation_id)

    # A conversation has one machine. `:gen_statem.start` with a `:via` name made this check too.
    case SuperPi.Conversation.Locator.whereis(conv_id) do
      pid when is_pid(pid) -> {:error, {:already_started, pid}}
      nil -> start_unnamed(conv_id, opts)
    end
  end

  defp start_unnamed(conv_id, opts) do
    {await_visible, opts} = Keyword.pop(opts, :await_visible, true)

    with {:ok, pid} <- :gen_statem.start_link(__MODULE__, opts, []) do
      case register(conv_id, pid) do
        :ok ->
          if await_visible,
            do:
              SuperPi.Conversation.RegistryWatch.await_registered(
                SuperPi.Conversation.Locator.key(conv_id),
                pid
              )

          {:ok, pid}

        {:error, reason} ->
          :gen_statem.stop(pid, :normal, @stop_timeout_ms)
          {:error, reason}
      end
    end
  end

  # Horde registers any caller's pid, so the machine does not register itself.
  defp register(conv_id, pid) do
    key = SuperPi.Conversation.Locator.key(conv_id)

    case Horde.Registry.register_name({SuperPi.Conversation.Locator.registry(), key}, pid) do
      :yes -> :ok
      :no -> {:error, {:already_started, SuperPi.Conversation.Locator.whereis(conv_id)}}
    end
  catch
    :exit, reason -> {:error, {:registry_unavailable, reason}}
  end

  def via_tuple(conversation_id) do
    {:via, Horde.Registry,
     {SuperPi.Conversation.Locator.registry(), SuperPi.Conversation.Locator.key(conversation_id)}}
  end

  @doc """
  Cancels the running turn: stops the LLM request or the running tool (with its OS processes),
  records a "cancelled" result for every tool call without a result, marks the durable task
  `cancelled`, replies `{:error, :cancelled}` to the waiting submit caller and returns to `:idle`.

  The subtree goes with it: the task's live children (subagents, also while the turn is parked in
  `:awaiting_children`) are aborted bottom-up by `TaskEngine.cancel_task/2`, which calls
  `abort_task!/1` on each, and the machines of those children are cancelled.
  """
  def cancel(pid_or_via) do
    :gen_statem.cast(pid_or_via, :cancel)
  end

  @doc """
  Tells the machine that a pending `pi.generation` task was stored for it (a scheduled run, see
  `SuperPi.Schedule`). An idle machine starts the task at once. A busy one starts it when its
  turn ends. A machine that is still recovering finds the task itself.
  """
  def resume_pending(pid_or_via) do
    :gen_statem.cast(pid_or_via, :resume_pending)
  end

  @doc """
  `submit/3` for entry points (gateway, RPC): a machine that exits or a call that times out is
  `{:error, reason}`, not an exit of the caller.
  """
  def safe_submit(pid_or_via, text, opts \\ []) do
    submit(pid_or_via, text, opts)
  catch
    :exit, reason -> {:error, reason}
  end

  @doc """
  Submits user input with mode `:queue` (default), `:steer` (preempts active tool batch/stream), or `:write` (passive append).

  A `:write` while a tool call has no result yet replies at once with
  `{:ok, %{mode: :write, entry_id: nil, deferred: true}}`. The text is stored when the batch has
  its results, so no user entry sits between a tool call and its result. A machine that stops
  before that loses the text, like a `:steer` text.

  The call stays synchronous: a `:queue` submit replies when its turn ends. Two options make a
  retry safe (`R5`):

    * `:timeout` also sets a deadline for the machine. A submit that waited behind a busy turn
      past its deadline is dropped with `{:error, :expired}`, so a caller that gave up never
      starts a turn later. The deadline is a Unix time (`SuperPi.Clock.system_ms/0`), so it
      holds across nodes up to clock skew. `:infinity` sets none.
    * `:request_id` makes the submit idempotent per conversation. A second submit with the same
      id starts no turn and gets the reply of the first (`SuperPi.Durable.Submissions`). Without
      an id, every submit starts a turn.
  """
  def submit(pid_or_via, text, opts \\ []) when is_binary(text) do
    mode = Keyword.get(opts, :mode, :queue)
    timeout = Keyword.get(opts, :timeout, 30_000)
    deadline = if is_integer(timeout), do: Clock.system_ms() + timeout
    :gen_statem.call(pid_or_via, {:submit_request, deadline, mode, text, opts}, timeout)
  end

  @doc """
  Runs manual compaction. During a turn the request waits until the conversation is idle, so a
  compaction never lands between a tool call and its result. `opts[:timeout]` (default 30 s)
  bounds the wait. Returns `{:ok, :noop}`, `{:ok, :cancelled}` or `{:ok, result}`.
  """
  def compact(pid_or_via, opts \\ []) do
    {timeout, opts} = Keyword.pop(opts, :timeout, 30_000)
    :gen_statem.call(pid_or_via, {:compact, opts}, timeout)
  end

  @doc """
  Returns the current `{:state, data}` snapshot of the `:gen_statem`.
  """
  def get_state(pid_or_via, timeout_ms \\ 5_000)
      when is_integer(timeout_ms) and timeout_ms > 0 do
    :gen_statem.call(pid_or_via, :get_state, timeout_ms)
  end

  @doc """
  Updates the active extension pipeline for the conversation machine.
  """
  def set_extensions(pid_or_via, extensions) when is_list(extensions) do
    :gen_statem.call(pid_or_via, {:set_extensions, extensions}, 5_000)
  end

  # --- :gen_statem Callbacks ---

  @impl :gen_statem
  def init(opts) do
    conv_id = Keyword.fetch!(opts, :conversation_id)
    extensions = Keyword.get(opts, :extensions, [])
    llm_responder = Keyword.get(opts, :llm_responder, &default_llm_responder/2)
    tool_executor = Keyword.get(opts, :tool_executor, &default_tool_executor/3)
    Logger.metadata(conversation_id: conv_id)

    data = %__MODULE__{
      conversation_id: conv_id,
      extensions: extensions,
      llm_responder: llm_responder,
      tool_executor: tool_executor
    }

    schedule_lease_heartbeat()
    {:ok, :recovering, data, [{:next_event, :internal, :reconcile}]}
  end

  # The task lease is extended from the machine process, on the `SuperPi.Clock` timer. A machine
  # that stops (or a node that stops) stops the heartbeat, and the lease runs out.
  defp schedule_lease_heartbeat,
    do: Clock.send_after(self(), :lease_heartbeat, SuperPi.Durable.Lease.heartbeat_interval_ms())

  # A task that was running when the machine's node stopped is pending again after the reconcile.
  # Resume it from the durable state: the user message is already stored, and nobody waits for a
  # reply. `config :super_pi, resume_pending_turns: false` leaves such tasks alone.
  #
  # A turn parked on its children (`waiting`) is parked again. One that the children woke while no
  # machine ran (`pending`, phase `awaiting_children`) goes on with their results.
  #
  # A turn that sleeps in a provider backoff (`sleeping`) whose wake time has passed (on
  # `SuperPi.Clock`) resumes now: the wake job did not run yet, or it ran without a machine. The
  # task keeps its retry count ("llm_retries"). When the wake time is still ahead, the machine
  # sleeps on the task again and arms its own wake timer for the time that is left, so the turn
  # does not depend on the wake job alone. The job and the timer can both fire: the first one
  # starts the task, the other finds it started and does nothing.
  defp resume_or_idle(%__MODULE__{} = data) do
    resume? = SuperPi.Config.get(:resume_pending_turns, true)
    parked = if resume?, do: TaskEngine.next_waiting_generation(data.conversation_id)

    pending =
      if resume? and is_nil(parked) do
        TaskEngine.next_pending_generation(data.conversation_id) ||
          TaskEngine.next_due_sleeping_generation(data.conversation_id, Clock.utc_now())
      end

    sleeping =
      if resume? and is_nil(parked) and is_nil(pending),
        do: TaskEngine.next_sleeping_generation(data.conversation_id)

    cond do
      parked || pending -> resume_task(data, parked, pending)
      sleeping -> resume_sleep(data, sleeping)
      true -> {:next_state, :idle, data}
    end
  end

  defp resume_task(%__MODULE__{} = data, parked, pending) do
    with %{id: _} = task <- parked || pending,
         {:ok, task} <-
           if(parked, do: {:ok, task}, else: TaskEngine.start_task(task.id, hold: true)) do
      Logger.info(
        "[Machine] resuming turn, task #{task.id}, attempt #{task.attempt}, status #{task.status}"
      )

      Logger.metadata(task_id: task.id)
      next_data = begin_resumed_turn(data, task)

      if task.status == "waiting", do: revive_subagents(task)

      if task.status == "waiting" or task.phase == "awaiting_children" do
        {:next_state, :awaiting_children, next_data, [{:next_event, :internal, :await_check}]}
      else
        {:next_state, :preparing_request, next_data, [{:next_event, :internal, :prepare}]}
      end
    else
      _ -> {:next_state, :idle, data}
    end
  end

  # The task stays `sleeping` and the machine holds no lease on it, like the machine that put it
  # to sleep: `wake_from_backoff` starts it with `hold: true`.
  defp resume_sleep(%__MODULE__{} = data, %TaskSchema{} = task) do
    remaining_ms = max(DateTime.diff(task.sleep_until, Clock.utc_now(), :millisecond), 0)

    Logger.info(
      "[Machine] turn of task #{task.id} sleeps in backoff, #{remaining_ms} ms left, " <>
        "retries #{restored_retries(task)}"
    )

    Logger.metadata(task_id: task.id)

    {:next_state, :sleeping_backoff, begin_resumed_turn(data, task),
     [{:state_timeout, remaining_ms, :wake_from_backoff}]}
  end

  defp begin_resumed_turn(%__MODULE__{} = data, %TaskSchema{} = task) do
    turn_span = SuperPi.Telemetry.turn_start(data.conversation_id, task.id)

    Event.publish(Event.turn_started(data.conversation_id, task.id, Storage.current_seq()))

    %__MODULE__{
      data
      | active_task_id: task.id,
        turn_task_id: task.id,
        turn_span: turn_span,
        turn_status: :ok,
        retry_count: restored_retries(task),
        stop_when_done: subagent_child?(data.conversation_id)
    }
  end

  # The retries that the turn used before the machine stopped. A task that stopped inside a model
  # call (`streaming_llm`) loses that call, and the lost call counts as one more attempt. Without
  # it, a call that crashes the machine every time would never reach the retry cap.
  defp restored_retries(%{state: state, phase: phase}) do
    retries =
      case state do
        %{"llm_retries" => n} when is_integer(n) and n >= 0 -> n
        _ -> 0
      end

    if phase == "streaming_llm", do: retries + 1, else: retries
  end

  defp subagent_child?(conversation_id) do
    match?(
      %{"subagentTaskId" => id} when is_integer(id),
      Doc.snapshot("conversation", conversation_id, "pi.agent")
    )
  end

  # Starts the configured MCP servers (once per server) so their tools are in the catalog
  # before the first request. A failure is logged by the manager and never stops the conversation.
  defp start_mcp_clients(conv_id) do
    if SuperPi.Config.get(:mcp_clients, true) do
      agent = Doc.snapshot("conversation", conv_id, "pi.agent") || %{}

      opts =
        case Map.get(agent, "globalConfigDir") do
          dir when is_binary(dir) -> [global_config_dir: dir]
          _ -> []
        end

      SuperPi.MCP.Manager.ensure_started(opts)
      SuperPi.MCP.Manager.declare_tools(conv_id)
    end

    :ok
  end

  defp maybe_start_mcp(%{mcp_started: true} = data), do: data

  defp maybe_start_mcp(data) do
    start_mcp_clients(data.conversation_id)
    %{data | mcp_started: true}
  end

  defp active_extensions(data) do
    agent = Doc.snapshot("conversation", data.conversation_id, "pi.agent") || %{}
    Extension.active(data.extensions, agent)
  end

  # --- State: :recovering ---

  @impl :gen_statem
  def handle_event(:enter, _old_state, :recovering, data) do
    publish_live_state(data, "recovering")
    :keep_state_and_data
  end

  def handle_event(:internal, :reconcile, :recovering, data) do
    # MCP servers start here, not in `init/1`: `init` runs inside the supervisor's start call, and
    # a slow server would block every other machine start. The first request still waits for it.
    try do
      # Configure the document read inside the transaction. A copy read earlier can be stale, and
      # writing it back would undo a `configure_agent!` made in between.
      Storage.configure_agent!(
        data.conversation_id,
        &Extension.configure_agent(data.extensions, &1)
      )

      data = maybe_start_mcp(data)
      _reconciled = TaskEngine.reconcile_on_open!(data.conversation_id)
      # Scratch directories left by tasks that ended while no machine ran (a crash, a failover).
      SuperPi.Env.Workspace.sweep()
      resume_or_idle(data)
    rescue
      e ->
        # The database is unreachable, say. Stop with a `:shutdown` reason: a supervisor does not
        # restart a transient child for it, so a failing conversation cannot drain the restart budget
        # that every conversation shares. The next request starts the machine again.
        Logger.error(
          "[Machine] recovery failed for conversation #{data.conversation_id}: #{Exception.message(e)}"
        )

        {:stop, {:shutdown, {:recovery_failed, Exception.message(e)}}}
    end
  end

  # --- State: :idle ---

  # `:handling_input` is not a turn: no live state, no turn end.
  def handle_event(:enter, :handling_input, :idle, _data), do: :keep_state_and_data

  def handle_event(:enter, _old_state, :idle, %__MODULE__{} = data) do
    publish_live_state(data, "idle")
    publish_turn_end(data)
    Logger.metadata(task_id: nil)
    TaskEngine.release_lease(data.conversation_id)
    SuperPi.Telemetry.turn_stop(data.turn_span, data.turn_status)
    # The task ended, so its scratch workspace is no longer needed.
    SuperPi.Env.Workspace.cleanup_scratch(data.conversation_id, data.turn_task_id)
    settle_subagent_task(data)

    reset = %__MODULE__{
      data
      | active_task_id: nil,
        steer_preempted: false,
        steer_messages: [],
        active_tool: nil,
        pending_tool_calls: [],
        completed_tool_results: [],
        await: nil,
        await_deadline_ms: nil,
        turn_span: nil,
        turn_task_id: nil,
        turn_status: :ok,
        after_run_continues: 0,
        turn_steps: 0
    }

    if data.stop_when_done and not is_nil(data.turn_task_id),
      do: {:stop, :normal, reset},
      else: {:keep_state, reset}
  end

  # The result of a hook task (`start_hook/3`), in whatever state the machine waits.
  def handle_event(
        :info,
        {ref, result},
        _state,
        %__MODULE__{active_hook: %{task: %Task{ref: ref}, next: next}} = data
      ) do
    Process.demonitor(ref, [:flush])
    hook_done(next, result, %__MODULE__{data | active_hook: nil})
  end

  # `guard_hooks/1` rescues a raise inside the task. An exit or a kill ends the task without a result.
  def handle_event(
        :info,
        {:DOWN, ref, :process, _pid, reason},
        _state,
        %__MODULE__{active_hook: %{task: %Task{ref: ref}, next: next}} = data
      ) do
    violation = %RuntimeError{message: "hook task exited: #{inspect(reason)}"}
    hook_done(next, {:violation, violation}, %__MODULE__{data | active_hook: nil})
  end

  def handle_event({:call, from}, :get_state, state, data) do
    {:keep_state_and_data, [{:reply, from, {state, data}}]}
  end

  # A lost lease exits the machine with `:fenced` (see `TaskEngine.heartbeat/1`). A database
  # error is only logged: the lease then runs out, and the next write fences this machine.
  def handle_event(:info, :lease_heartbeat, _state, %__MODULE__{} = data) do
    try do
      if data.active_task_id, do: TaskEngine.heartbeat(data.active_task_id)
    rescue
      e -> Logger.warning("[Machine] lease heartbeat failed: #{Exception.message(e)}")
    end

    schedule_lease_heartbeat()
    :keep_state_and_data
  end

  def handle_event({:call, from}, {:set_extensions, extensions}, _state, %__MODULE__{} = data) do
    {:keep_state, %__MODULE__{data | extensions: extensions}, [{:reply, from, :ok}]}
  end

  def handle_event(:cast, :cancel, :idle, _data) do
    :keep_state_and_data
  end

  def handle_event(:cast, :resume_pending, :idle, %__MODULE__{} = data) do
    case resume_or_idle(data) do
      {:next_state, :idle, _data} -> :keep_state_and_data
      other -> other
    end
  end

  def handle_event(:cast, :resume_pending, busy_state, _data)
      when busy_state != :sleeping_backoff do
    {:keep_state_and_data, [:postpone]}
  end

  def handle_event(:cast, :cancel, _state, %__MODULE__{} = data) do
    shutdown_task(data.active_llm_task)
    data = clear_llm_call(data)
    hook_call = cancel_active_hook(data.active_hook)
    running_call = cancel_active_tool(data) ++ hook_call

    record_skipped_results(
      data.conversation_id,
      running_call ++ data.pending_tool_calls,
      @cancel_tool_text
    )

    data = flush_steer_messages(data)
    cancel_active_task(data.active_task_id)

    replies = if data.reply_from, do: [{:reply, data.reply_from, {:error, :cancelled}}], else: []

    {:next_state, :idle,
     %__MODULE__{
       data
       | reply_from: nil,
         turn_status: {:error, :cancelled},
         active_task_id: nil,
         active_llm_task: nil,
         active_tool: nil,
         active_hook: nil,
         pending_tool_calls: [],
         completed_tool_results: [],
         await: nil,
         await_deadline_ms: nil,
         retry_count: 0
     }, replies}
  end

  # Admission of every `Machine.submit/3`. A postponed submit comes back here after each state
  # change, so an expired one is dropped when the machine next looks at it.
  def handle_event(
        {:call, from},
        {:submit_request, deadline, mode, text, opts},
        state,
        %__MODULE__{} = data
      ) do
    if expired?(deadline) do
      {:keep_state_and_data, [{:reply, from, {:error, :expired}}]}
    else
      case duplicate_reply(state, mode, opts, data) do
        nil ->
          # The deadline travels on, so `hook_done/3` checks it again after `on_input`.
          opts = Keyword.put(opts, :deadline, deadline)
          handle_event({:call, from}, {:submit, mode, text, opts}, state, data)

        reply ->
          {:keep_state_and_data, [{:reply, from, reply}]}
      end
    end
  end

  # Passive `:write` submission in ANY state appends to history without triggering generation.
  # While a tool call has no result yet, the text waits like a steer text does (but it does not
  # preempt the batch): a user entry between the call and its result makes a provider refuse the
  # history, and a compaction can cut there. The caller gets its reply at once, with no entry id.
  def handle_event(
        {:call, from},
        {:submit, :write, text, _opts},
        state,
        %__MODULE__{} = data
      ) do
    if tool_call_open?(state, data) do
      if length(data.deferred_writes) >= @deferred_writes_max do
        {:keep_state_and_data, [{:reply, from, {:error, :queue_full}}]}
      else
        {:keep_state, %__MODULE__{data | deferred_writes: [text | data.deferred_writes]},
         [{:reply, from, {:ok, %{mode: :write, entry_id: nil, deferred: true}}}]}
      end
    else
      entry = append_write!(data.conversation_id, text)
      {:keep_state_and_data, [{:reply, from, {:ok, %{mode: :write, entry_id: entry.id}}}]}
    end
  end

  def handle_event(
        {:call, from},
        {:submit, mode, raw_text, submit_opts},
        :idle,
        %__MODULE__{} = data
      )
      when mode in [:queue, :steer] do
    ctx = hook_ctx(data)

    # `reply_from` lets `cancel` answer the caller while `on_input` runs.
    {:next_state, :handling_input,
     start_hook(
       %__MODULE__{data | reply_from: from},
       {:input, submit_opts},
       fn -> Extension.run_on_input(active_extensions(data), raw_text, ctx) end
     )}
  end

  def handle_event(:enter, _old_state, :handling_input, _data), do: :keep_state_and_data

  def handle_event({:call, from}, {:compact, opts}, :idle, %__MODULE__{} = data) do
    {:next_state, :compacting, %__MODULE__{data | reply_from: from},
     [{:next_event, :internal, {:run_compaction, opts}}]}
  end

  # A parked turn has no tool call without a result, so compaction is safe and the caller need not wait.
  def handle_event({:call, from}, {:compact, opts}, :awaiting_children, %__MODULE__{} = data) do
    {:keep_state_and_data, [{:reply, from, compact_history(data, opts)}]}
  end

  # Compaction during a turn could cut between a tool call and its result: wait for `:idle`.
  def handle_event({:call, _from}, {:compact, _opts}, state, _data) when state != :idle do
    {:keep_state_and_data, [:postpone]}
  end

  # --- Queued `:queue` submissions while busy use `:postpone` (`REQ-FSM-03`) ---
  def handle_event({:call, _from}, {:submit, :queue, _text, _opts}, busy_state, _data)
      when busy_state not in [:idle, :recovering] do
    {:keep_state_and_data, [:postpone]}
  end

  # --- Preemptive `:steer` submission while executing tools or streaming (`REQ-FSM-03`) ---
  # The running step finishes first. The steer text is stored after the assistant entry and the
  # results of all its tool calls, so no user entry ever splits a tool call from its result.
  def handle_event(
        {:call, from},
        {:submit, :steer, text, _opts},
        busy_state,
        %__MODULE__{} = data
      )
      when busy_state in [:streaming_llm, :executing_tools] do
    if length(data.steer_messages) >= @steer_messages_max do
      {:keep_state_and_data, [{:reply, from, {:error, :queue_full}}]}
    else
      {:keep_state,
       %__MODULE__{data | steer_preempted: true, steer_messages: [text | data.steer_messages]},
       [{:reply, from, {:ok, :steered}}]}
    end
  end

  # The rate-limited attempt stored no assistant entry, so the steer text goes in now and the
  # turn starts again at once. The task leaves `sleeping`; its wake job then does nothing.
  def handle_event(
        {:call, from},
        {:submit, :steer, text, _opts},
        :sleeping_backoff,
        %__MODULE__{} = data
      ) do
    case data.active_task_id
         |> TaskEngine.start_task(hold: true)
         |> check_task(data.active_task_id, "resume after steer") do
      :ok ->
        data =
          flush_steer_messages(%__MODULE__{data | steer_messages: [text | data.steer_messages]})

        {:next_state, :preparing_request, data,
         [{:reply, from, {:ok, :steered}}, {:next_event, :internal, :prepare}]}

      {:error, reason} ->
        {:next_state, :idle, data, actions} =
          finish_run_with_error(
            %__MODULE__{data | steer_messages: [text | data.steer_messages]},
            {:task_transition_failed, reason}
          )

        {:next_state, :idle, data, [{:reply, from, {:ok, :steered}} | actions]}
    end
  end

  # Wait for `:steer` if in other transitional states
  def handle_event({:call, _from}, {:submit, :steer, _text, _opts}, _other_state, _data) do
    {:keep_state_and_data, [:postpone]}
  end

  # --- State: :preparing_request ---

  def handle_event(:enter, _old_state, :preparing_request, %__MODULE__{} = data) do
    publish_live_state(data, "preparing_request")
    :keep_state_and_data
  end

  def handle_event(:internal, :prepare, :preparing_request, %__MODULE__{} = data) do
    data = maybe_start_mcp(data)
    ctx = hook_ctx(data)

    agent_doc = Doc.snapshot("conversation", data.conversation_id, "pi.agent") || %{}

    {:keep_state,
     start_hook(data, {:agent_start, ctx, agent_doc}, fn ->
       Extension.run_agent_start(active_extensions(data), agent_doc, ctx)
     end)}
  end

  # --- State: :streaming_llm ---

  def handle_event(:enter, _old_state, :streaming_llm, %__MODULE__{} = data) do
    publish_live_state(data, "streaming_llm")
    :keep_state_and_data
  end

  def handle_event(:internal, {:invoke_llm, payload}, :streaming_llm, %__MODULE__{} = data) do
    # `llm_retries` sets the backoff ceiling inside the provider.
    ctx = Map.put(hook_ctx(data), :llm_retries, data.retry_count)
    responder = data.llm_responder
    log_metadata = Logger.metadata()
    otel_ctx = SuperPi.Telemetry.current_ctx()
    model = Map.get(payload, :model, "unknown")

    task =
      SandboxRunner.start_owned(fn ->
        Logger.metadata(log_metadata)
        SuperPi.Telemetry.attach(otel_ctx)

        try do
          SuperPi.Telemetry.llm_span(model, fn -> responder.(payload, ctx) end)
        rescue
          e -> {:error, {:raised, e}}
        catch
          :exit, reason -> {:error, {:exit, reason}}
        end
      end)

    # A deadline for the whole call. `receive_timeout` only bounds the idle time of one read, so a
    # slow stream could keep the machine here for ever. The timer uses `SuperPi.Clock`, so a test
    # can advance it. A `state_timeout` would keep the real clock.
    timer = Clock.send_after(self(), {:llm_deadline, task.ref}, llm_call_deadline_ms())

    {:keep_state, %__MODULE__{data | active_llm_task: task, llm_deadline_timer: timer}}
  end

  def handle_event(
        :info,
        {:llm_deadline, ref},
        :streaming_llm,
        %__MODULE__{active_llm_task: %Task{ref: ref} = task} = data
      ) do
    Task.shutdown(task, :brutal_kill)
    reason = {:llm_deadline, llm_call_deadline_ms()}

    # The result clause below ends the turn, as for any other model error.
    {:keep_state, data, [{:next_event, :info, {ref, {:error, reason}}}]}
  end

  def handle_event(
        :info,
        {ref, task_res},
        :streaming_llm,
        %__MODULE__{active_llm_task: %Task{ref: ref}} = data
      ) do
    Process.demonitor(ref, [:flush])
    handle_llm_result(clear_llm_call(data), task_res)
  end

  def handle_event(
        :info,
        {:DOWN, ref, :process, _pid, reason},
        :streaming_llm,
        %__MODULE__{active_llm_task: %Task{ref: ref}} = data
      ) do
    next_data = flush_steer_messages(clear_llm_call(data))

    if next_data.active_task_id do
      TaskEngine.fail_task(next_data.active_task_id, %{"error" => inspect(reason)})
    end

    actions =
      if next_data.reply_from do
        [{:reply, next_data.reply_from, {:error, reason}}]
      else
        []
      end

    {:next_state, :idle,
     %__MODULE__{
       next_data
       | reply_from: nil,
         active_task_id: nil,
         retry_count: 0,
         turn_status: {:error, reason}
     }, actions}
  end

  # --- State: :sleeping_backoff ---

  def handle_event(:enter, _old_state, :sleeping_backoff, %__MODULE__{} = data) do
    publish_live_state(data, "sleeping_backoff")
    :keep_state_and_data
  end

  def handle_event(:state_timeout, :wake_from_backoff, :sleeping_backoff, %__MODULE__{} = data),
    do: wake_from_backoff(data)

  # The wake job woke the task (`pending`) before this machine's own timer fired, for example
  # because the job runs on database time and the timer on `SuperPi.Clock`. Go on at once. A task
  # that still sleeps was not woken: the cast came for another task, so it waits like any other.
  def handle_event(:cast, :resume_pending, :sleeping_backoff, %__MODULE__{} = data) do
    case data.active_task_id && TaskEngine.get_task(data.active_task_id) do
      %TaskSchema{status: "pending"} -> wake_from_backoff(data)
      _ -> {:keep_state_and_data, [:postpone]}
    end
  end

  # --- State: :awaiting_children ---

  def handle_event(:enter, _old_state, :awaiting_children, %__MODULE__{} = data) do
    publish_live_state(data, "awaiting_children")
    deadline_ms = Clock.system_ms() + await_timeout_ms_max()
    {:keep_state, %__MODULE__{data | await_deadline_ms: deadline_ms}}
  end

  def handle_event(:internal, :await_check, :awaiting_children, %__MODULE__{} = data),
    do: await_check(data)

  def handle_event(:state_timeout, :await_check, :awaiting_children, %__MODULE__{} = data),
    do: await_check(data)

  # From `TaskEngine`, after the commit that woke the task. A message for an older task is ignored.
  def handle_event(:info, {:task_woken, task_id}, :awaiting_children, %__MODULE__{
        active_task_id: task_id
      }),
      do: {:keep_state_and_data, [{:next_event, :internal, :await_check}]}

  # --- State: :executing_tools ---

  def handle_event(:enter, _old_state, :executing_tools, %__MODULE__{} = data) do
    publish_live_state(data, "executing_tools")
    :keep_state_and_data
  end

  def handle_event(
        event_type,
        :next_tool,
        :executing_tools,
        %__MODULE__{steer_preempted: true} = data
      )
      when event_type in [:internal, :info] do
    # A steer arrived mid-batch: the rest of the batch gets "skipped" results, then the steer
    # text goes in and the next request starts.
    record_skipped_results(data.conversation_id, data.pending_tool_calls, @steer_skip_text)
    data = flush_steer_messages(%__MODULE__{data | pending_tool_calls: []})
    next_after_tools(data)
  end

  def handle_event(
        event_type,
        :next_tool,
        :executing_tools,
        %__MODULE__{pending_tool_calls: []} = data
      )
      when event_type in [:internal, :info] do
    # Every call has its result now, so the writes that waited can go in.
    data = flush_deferred_writes(data)
    ctx = hook_ctx(data)
    results = Enum.reverse(data.completed_tool_results)

    has_terminate? =
      Enum.any?(results, fn res ->
        get_in(res, ["control", "terminate"]) == true
      end)

    if has_terminate? do
      {:next_state, :settling_run, data, [{:next_event, :internal, :settle}]}
    else
      {:keep_state,
       start_hook(data, :after_tools, fn ->
         Extension.run_after_tools(active_extensions(data), results, ctx)
       end)}
    end
  end

  def handle_event(
        event_type,
        :next_tool,
        :executing_tools,
        %__MODULE__{pending_tool_calls: [tc | rest], active_tool: nil} = data
      )
      when event_type in [:internal, :info] do
    tool_name = Map.get(tc, "name", "unknown")
    tool_id = Map.get(tc, "id", "call_0")
    ctx = data |> hook_ctx() |> Map.put(:tool_call_id, tool_id)
    raw_args = Map.get(tc, "arguments", %{})
    data = %__MODULE__{data | pending_tool_calls: rest}

    {:keep_state,
     start_hook(data, {:before_tool, tc, ctx}, fn ->
       Extension.run_before_tool(active_extensions(data), tool_name, raw_args, ctx)
     end)}
  end

  def handle_event(
        :info,
        {ref, tool_result},
        :executing_tools,
        %__MODULE__{active_tool: %{task: %Task{ref: ref}}} = data
      ) do
    Process.demonitor(ref, [:flush])
    publish_tool_completed(data, tool_result)
    finish_tool(%__MODULE__{data | active_tool: nil}, tool_result)
  end

  # A hook raised in the tool task, or the task was killed.
  def handle_event(
        :info,
        {:DOWN, ref, :process, _pid, reason},
        :executing_tools,
        %__MODULE__{active_tool: %{task: %Task{ref: ref}, call: tc}} = data
      ) do
    tool_result = %{
      "tool_call_id" => Map.get(tc, "id", "call_0"),
      "name" => Map.get(tc, "name", "unknown"),
      "is_error" => true,
      "output" => "Tool execution error: #{inspect(reason)}",
      "structured_output" => nil,
      "details" => %{"crashed" => true}
    }

    publish_tool_completed(data, tool_result)
    finish_tool(%__MODULE__{data | active_tool: nil}, tool_result)
  end

  # --- State: :compacting ---

  def handle_event(:enter, _old_state, :compacting, %__MODULE__{} = data) do
    publish_live_state(data, "compacting")
    :keep_state_and_data
  end

  def handle_event(:internal, {:run_compaction, opts}, :compacting, %__MODULE__{} = data) do
    compaction_reply = compact_history(data, opts)

    actions =
      if data.reply_from do
        [{:reply, data.reply_from, compaction_reply}]
      else
        []
      end

    {:next_state, :idle, %__MODULE__{data | reply_from: nil}, actions}
  end

  # --- State: :settling_run ---

  def handle_event(:enter, _old_state, :settling_run, %__MODULE__{} = data) do
    publish_live_state(data, "settling_run")
    :keep_state_and_data
  end

  def handle_event(:internal, :verify_run, :settling_run, %__MODULE__{} = data) do
    ctx = hook_ctx(data)
    summary = %{last_message: data.last_assistant_message, conversation_id: data.conversation_id}

    {:keep_state,
     start_hook(data, :after_run, fn ->
       Extension.run_after_run(active_extensions(data), summary, ctx)
     end)}
  end

  def handle_event(:internal, :settle, :settling_run, %__MODULE__{} = data) do
    complete_run(data)
  end

  # --- Catch-all event handlers for unhandled messages ---

  def handle_event({:call, from}, msg, _state, _data) do
    {:keep_state_and_data, [{:reply, from, {:error, {:unhandled, msg}}}]}
  end

  def handle_event(event_type, event_content, state, _data) do
    Logger.debug(
      "[Machine] ignoring unexpected event #{inspect(event_type)} #{inspect(event_content)} in state #{inspect(state)}"
    )

    :keep_state_and_data
  end

  # --- Helpers ---

  # Killing a hook task ends the OS processes of its commands. A `before_tool` hook has no result
  # for its call yet, like a running tool.
  defp cancel_active_hook(nil), do: []

  defp cancel_active_hook(%{task: task, next: {:before_tool, tc, _ctx}}) do
    shutdown_task(task)
    [tc]
  end

  defp cancel_active_hook(%{task: task}) do
    shutdown_task(task)
    []
  end

  # Killing the tool task ends its sandbox task and the OS processes under it.
  defp cancel_active_tool(%__MODULE__{active_tool: nil}), do: []

  defp cancel_active_tool(%__MODULE__{active_tool: %{task: task, call: call}} = data) do
    shutdown_task(task)
    publish_cancelled_tool(data, call)
    [call]
  end

  # The children of a parked turn: `cancel_task/2` aborts their tasks (the subtree), then their
  # machines stop. A child machine that kept running would go on spending tokens for nobody.
  defp cancel_active_task(nil), do: :ok

  defp cancel_active_task(task_id) do
    children =
      task_id
      |> TaskEngine.live_children()
      |> Enum.filter(&(&1.kind == "pi.subagent"))

    task_id
    |> TaskEngine.cancel_task(%{"reason" => "cancelled"})
    |> check_task(task_id, "cancel")

    stop_subagents(children)
  end

  defp handle_llm_result(%__MODULE__{} = next_data, {:ok, assistant_msg}) do
    ctx = hook_ctx(next_data)
    usage = Map.get(assistant_msg, "usage") || %{}

    with {:ok, totals} <- record_usage!(next_data.conversation_id, usage) do
      Event.publish(Event.usage_updated(next_data.conversation_id, next_data.turn_task_id, totals))
    end

    # `after_response` runs before tool dispatch: what it returns is stored and dispatched.
    {:keep_state,
     start_hook(next_data, {:after_response, usage}, fn ->
       Extension.run_after_response(active_extensions(next_data), assistant_msg, ctx)
     end)}
  end

  defp handle_llm_result(%__MODULE__{} = next_data, {:retry_after, delay_ms}) do
    max_retries = SuperPi.AI.Retry.max_retries()

    if next_data.retry_count < max_retries do
      schedule_llm_backoff(next_data, delay_ms, max_retries)
    else
      fail_llm_turn(
        next_data,
        :llm_retries_exhausted,
        "Model provider retry cap exceeded (#{max_retries} retries)"
      )
    end
  end

  defp handle_llm_result(%__MODULE__{} = next_data, {:error, reason}) do
    err_msg = format_llm_error(reason)
    fail_llm_turn(next_data, err_msg, err_msg)
  end

  defp schedule_llm_backoff(%__MODULE__{} = next_data, delay_ms, max_retries) do
    retries = next_data.retry_count + 1

    # Watchers may already hold text deltas of this attempt. The next attempt streams its own.
    Event.publish(Event.stream_reset(next_data.conversation_id, next_data.turn_task_id, delay_ms))

    Event.publish(
      Event.notice(
        next_data.conversation_id,
        next_data.turn_task_id,
        "warning",
        "The model provider failed or is busy, retrying in #{delay_ms} ms " <>
          "(retry #{retries} of #{max_retries})"
      )
    )

    wake_at = DateTime.add(Clock.utc_now(), delay_ms, :millisecond)

    if next_data.active_task_id do
      next_data.active_task_id
      |> TaskEngine.sleep_until(wake_at, %{"phase" => "backoff", "llm_retries" => retries})
      |> check_task(next_data.active_task_id, "sleep")
    end

    {:next_state, :sleeping_backoff, %__MODULE__{next_data | retry_count: retries},
     [{:state_timeout, delay_ms, :wake_from_backoff}]}
  end

  defp format_llm_error({:raised, %{message: msg}}), do: msg
  defp format_llm_error({:raised, e}) when is_exception(e), do: Exception.message(e)

  defp format_llm_error({:llm_deadline, ms}),
    do: "The model call ran longer than its deadline of #{ms} ms"

  defp format_llm_error(other), do: SuperPi.AI.Provider.format_error(other)

  defp fail_llm_turn(%__MODULE__{} = next_data, reply_reason, task_error) do
    if next_data.active_task_id do
      TaskEngine.fail_task(next_data.active_task_id, %{"error" => task_error})
    end

    next_data = flush_steer_messages(next_data)

    actions =
      if next_data.reply_from do
        [{:reply, next_data.reply_from, {:error, reply_reason}}]
      else
        []
      end

    {:next_state, :idle,
     %__MODULE__{
       next_data
       | reply_from: nil,
         active_task_id: nil,
         retry_count: 0,
         turn_status: {:error, reply_reason}
     }, actions}
  end

  defp expired?(deadline), do: is_integer(deadline) and Clock.system_ms() >= deadline

  # The reply for a submit whose `request_id` was stored before, or `nil`. Only an idle machine
  # checks: a busy one postpones the submit, so a retry waits for the first turn to end.
  defp duplicate_reply(:idle, mode, opts, %__MODULE__{} = data) when mode in [:queue, :steer] do
    case Submissions.existing(data.conversation_id, Keyword.get(opts, :request_id)) do
      nil -> nil
      submission -> Submissions.outcome(submission)
    end
  end

  defp duplicate_reply(_state, _mode, _opts, _data), do: nil

  # Completes the durable task, compacts if the policy says so and answers the submit caller.
  defp complete_run(%__MODULE__{} = data) do
    if data.active_task_id do
      data.active_task_id
      |> TaskEngine.complete_task(%{"assistantMessage" => data.last_assistant_message})
      |> check_task(data.active_task_id, "complete")
    end

    case SuperPi.Compaction.check_policy(data.conversation_id) do
      {:threshold, _} ->
        data.conversation_id
        |> SuperPi.Compaction.compact!(:threshold)
        |> then(&publish_compaction(data.conversation_id, &1))

      {:background, _} ->
        SuperPi.Compaction.compact!(data.conversation_id, :background, enqueue: true)

      :none ->
        :ok
    end

    actions =
      if data.reply_from,
        do: [{:reply, data.reply_from, {:ok, data.last_assistant_message}}],
        else: []

    {:next_state, :idle,
     %__MODULE__{
       data
       | active_task_id: nil,
         reply_from: nil,
         pending_tool_calls: [],
         completed_tool_results: []
     }, actions}
  end

  defp wake_from_backoff(%__MODULE__{} = data) do
    resumed =
      if data.active_task_id,
        do:
          data.active_task_id
          |> TaskEngine.start_task(hold: true)
          |> check_task(data.active_task_id, "wake"),
        else: :ok

    case resumed do
      :ok -> {:next_state, :preparing_request, data, [{:next_event, :internal, :prepare}]}
      {:error, reason} -> finish_run_with_error(data, {:task_transition_failed, reason})
    end
  end

  # Compacts and announces it. Runs in `:compacting`, and in `:awaiting_children`, where the history
  # is whole: every tool call has its result.
  defp compact_history(%__MODULE__{} = data, opts) do
    ctx = hook_ctx(data)
    {visible, _graph} = Context.visible_entries_with_graph(data.conversation_id)

    hook_result =
      guard_hooks(fn ->
        Extension.run_before_compact(
          active_extensions(data),
          %{entries: visible, opts: opts},
          ctx
        )
      end)

    compaction_reply =
      case hook_result do
        {:violation, e} ->
          publish_violation(data, e)
          {:error, Exception.message(e)}

        {:ok, :cancel} ->
          {:ok, :cancelled}

        {:ok, {:compacted, summary_text, custom_data}} ->
          head_id = find_compaction_cutoff_id(visible)

          entry =
            Storage.append_entry!(
              data.conversation_id,
              "pi.compaction",
              Map.merge(%{"summary" => summary_text}, custom_data),
              head_entry_id: head_id
            )

          {:ok, %{entry_id: entry.id, summary: summary_text, head_entry_id: head_id}}

        {:ok, :default} ->
          case SuperPi.Compaction.compact!(data.conversation_id, :manual, opts) do
            {:ok, %{entry: entry, summary: summary_text, head_entry_id: head_id} = res} ->
              {:ok,
               %{
                 entry_id: entry.id,
                 summary: summary_text,
                 head_entry_id: head_id,
                 compacted_count: Map.get(res, :compacted_count),
                 kept_count: Map.get(res, :kept_count)
               }}

            {:ok, :noop} ->
              {:ok, :noop}
          end
      end

    publish_compaction(data.conversation_id, compaction_reply)
    compaction_reply
  end

  defp publish_compaction(conv_id, {:ok, %{head_entry_id: head, summary: summary}}),
    do: Event.publish(Event.compaction_completed(conv_id, head, summary))

  defp publish_compaction(_conv_id, _other), do: :ok

  defp prepare_request(data, ctx, agent_doc, stored_agent, mutated_agent) do
    if stored_agent != agent_doc do
      Storage.configure_agent!(data.conversation_id, stored_agent)
    end

    sections =
      case Map.get(mutated_agent, "systemSections") do
        list when is_list(list) -> list
        _ -> [%{"id" => "core", "content" => "You are Super-Pi-BEAM."}]
      end

    # Only tools that the workspace can serve are offered (`SuperPi.Env.Workspace`).
    tools =
      Map.get(mutated_agent, "tools", [])
      |> SuperPi.Env.Workspace.offered_tools(mutated_agent)

    # One read of the history serves the system-state check and the derivation.
    {visible, graph} = Context.visible_entries_for_context(data.conversation_id)

    {_change, system_entry} =
      Context.ensure_system_state!(data.conversation_id, sections, tools, visible)

    derived = Context.derive(data.conversation_id, {visible ++ List.wrap(system_entry), graph})

    {:keep_state,
     start_hook(data, {:before_request, ctx, mutated_agent}, fn ->
       Extension.run_before_request(active_extensions(data), derived, ctx)
     end)}
  end

  defp dispatch_request(data, ctx, mutated_agent, derived) do
    effective_payload_model =
      Map.get(derived, :model) || Map.get(mutated_agent, "model", "claude-sonnet-4-5")

    provider_payload = %{
      model: effective_payload_model,
      messages: derived.messages,
      system_sections: derived.system_sections,
      tools: derived.tools,
      json_schema: Map.get(mutated_agent, "jsonSchema")
    }

    {:keep_state,
     start_hook(data, :provider_request, fn ->
       Extension.run_before_provider_request(active_extensions(data), provider_payload, ctx)
     end)}
  end

  # Stores the assistant message (as `after_response` left it) and dispatches its tool calls.
  defp handle_response(%__MODULE__{} = next_data, assistant_msg, usage) do
    content =
      case Map.get(assistant_msg, "content") do
        list when is_list(list) -> list
        _ -> []
      end

    Storage.append_entry!(next_data.conversation_id, "pi.message", %{
      "role" => "assistant",
      "content" => content,
      "usage" => usage
    })

    Event.publish(
      Event.message_completed(
        next_data.conversation_id,
        next_data.turn_task_id,
        "assistant",
        content,
        usage
      )
    )

    tool_calls =
      content
      |> Enum.filter(fn b -> is_map(b) and Map.get(b, "type") == "tool_call" end)

    next_data = %__MODULE__{next_data | last_assistant_message: assistant_msg, retry_count: 0}

    cond do
      next_data.steer_preempted ->
        record_skipped_results(next_data.conversation_id, tool_calls, @steer_skip_text)

        {:next_state, :preparing_request, flush_steer_messages(next_data),
         [{:next_event, :internal, :prepare}]}

      tool_calls != [] and length(tool_calls) > @tool_calls_per_turn_max ->
        record_skipped_results(next_data.conversation_id, tool_calls, @violation_skip_text)
        finish_run_with_error(next_data, :too_many_tool_calls)

      tool_calls != [] and next_data.turn_steps >= turn_steps_max() ->
        record_skipped_results(next_data.conversation_id, tool_calls, @violation_skip_text)
        finish_run_with_error(next_data, :max_turn_steps_exceeded)

      tool_calls != [] ->
        if next_data.active_task_id do
          TaskEngine.checkpoint_task(next_data.active_task_id, "executing_tools", %{
            "toolCount" => length(tool_calls)
          })
        end

        send(self(), :next_tool)

        {:next_state, :executing_tools,
         %__MODULE__{
           next_data
           | pending_tool_calls: tool_calls,
             completed_tool_results: [],
             turn_steps: next_data.turn_steps + 1
         }}

      true ->
        {:next_state, :settling_run, next_data, [{:next_event, :internal, :verify_run}]}
    end
  end

  # Runs a hook in an owned, unlinked task, so the machine keeps handling `cancel`, `steer` and
  # `get_state` while the hook blocks. `next` tells `hook_done/3` what to do with the result. The
  # caller returns the new data in a `:keep_state` or `:next_state` tuple and waits for the result.
  defp start_hook(%__MODULE__{} = data, next, fun) do
    log_metadata = Logger.metadata()
    otel_ctx = SuperPi.Telemetry.current_ctx()

    task =
      SandboxRunner.start_owned(fn ->
        Logger.metadata(log_metadata)
        SuperPi.Telemetry.attach(otel_ctx)
        guard_hooks(fun)
      end)

    %__MODULE__{data | active_hook: %{task: task, next: next}}
  end

  # Continues after a hook task. `result` is `{:ok, value}` or `{:violation, exception}`, as
  # `guard_hooks/1` returns it. `data` is current: a steer may have arrived while the hook ran.
  defp hook_done({:input, submit_opts}, result, %__MODULE__{reply_from: from} = data) do
    data = %__MODULE__{data | reply_from: nil}

    case result do
      {:violation, e} ->
        # No turn has started, so there is nothing to fail: the caller gets the error.
        publish_violation(data, e)
        {:next_state, :idle, data, [{:reply, from, {:error, Exception.message(e)}}]}

      {:ok, {:error, message}} ->
        {:next_state, :idle, data, [{:reply, from, {:error, message}}]}

      {:ok, :handled} ->
        {:next_state, :idle, data, [{:reply, from, {:ok, :handled_by_extension}}]}

      {:ok, {:continue, transformed_text, media}} ->
        # `on_input` may have run past the deadline of a caller that gave up.
        if expired?(Keyword.get(submit_opts, :deadline)),
          do: {:next_state, :idle, data, [{:reply, from, {:error, :expired}}]},
          else: start_turn(data, from, submit_opts, transformed_text, media)
    end
  end

  defp hook_done({:agent_start, ctx, agent_doc}, result, data) do
    case result do
      {:ok, {stored_agent, mutated_agent}} ->
        prepare_request(data, ctx, agent_doc, stored_agent, mutated_agent)

      {:violation, e} ->
        fail_on_violation(data, e)
    end
  end

  defp hook_done({:before_request, ctx, mutated_agent}, result, data) do
    case result do
      {:ok, derived} -> dispatch_request(data, ctx, mutated_agent, derived)
      {:violation, e} -> fail_on_violation(data, e)
    end
  end

  defp hook_done(:provider_request, result, data) do
    case result do
      {:violation, e} ->
        fail_on_violation(data, e)

      {:ok, {:ok, final_payload}} ->
        checkpoint =
          if data.active_task_id,
            do:
              data.active_task_id
              |> TaskEngine.checkpoint_task("streaming_llm", %{
                "model" => final_payload.model,
                "llm_retries" => data.retry_count
              })
              |> check_task(data.active_task_id, "checkpoint"),
            else: :ok

        case checkpoint do
          :ok ->
            {:next_state, :streaming_llm, data,
             [{:next_event, :internal, {:invoke_llm, final_payload}}]}

          {:error, reason} ->
            finish_run_with_error(data, {:task_transition_failed, reason})
        end

      {:ok, {:abort, reason}} ->
        finish_run_with_error(data, reason)
    end
  end

  defp hook_done({:after_response, usage}, result, data) do
    case result do
      {:ok, assistant_msg} -> handle_response(data, assistant_msg, usage)
      {:violation, e} -> fail_on_violation(data, e)
    end
  end

  defp hook_done({:before_tool, tc, ctx}, result, data) do
    tool_name = Map.get(tc, "name", "unknown")
    tool_id = Map.get(tc, "id", "call_0")

    case result do
      {:violation, e} ->
        fail_on_violation_with_open_calls(data, [tc | data.pending_tool_calls], e)

      {:ok, {:block, reason}} ->
        Event.publish(
          Event.tool_blocked(data.conversation_id, data.turn_task_id, tool_id, tool_name, reason)
        )

        finish_tool(data, %{
          "tool_call_id" => tool_id,
          "name" => tool_name,
          "is_error" => true,
          "output" => "Blocked by extension: #{reason}",
          "structured_output" => nil,
          "details" => %{"blocked" => true}
        })

      {:ok, decision} when elem(decision, 0) in [:allow, :allow_overwritten] ->
        {validated_args, overwritten_keys} =
          case decision do
            {:allow, a} -> {a, []}
            {:allow_overwritten, a, keys} -> {a, keys}
          end

        start_tool(data, tc, ctx, validated_args, overwritten_keys)
    end
  end

  defp hook_done(:after_tools, result, data) do
    case result do
      {:violation, e} ->
        fail_on_violation(data, e)

      {:ok, {:steer, steer_msg}} ->
        Storage.append_entry!(data.conversation_id, "pi.message", %{
          "role" => "user",
          "content" => [%{"type" => "text", "text" => steer_msg}]
        })

        next_after_tools(data)

      {:ok, {:handoff, handoff_cfg}} ->
        Storage.configure_agent!(data.conversation_id, handoff_cfg)
        next_after_tools(data)

      {:ok, :terminate} ->
        {:next_state, :settling_run, data, [{:next_event, :internal, :settle}]}

      {:ok, :continue} ->
        next_after_tools(data)
    end
  end

  defp hook_done(:after_run, result, %__MODULE__{} = data) do
    case result do
      {:violation, e} ->
        fail_on_violation(data, e)

      {:ok, {:continue, verification_prompt}} ->
        if data.after_run_continues >= after_run_continues_max() do
          finish_run_with_error(data, :max_continuations_exceeded)
        else
          Storage.append_entry!(data.conversation_id, "pi.message", %{
            "role" => "user",
            "content" => [%{"type" => "text", "text" => verification_prompt}]
          })

          next_data = %__MODULE__{
            data
            | after_run_continues: data.after_run_continues + 1,
              turn_steps: data.turn_steps + 1
          }

          {:next_state, :preparing_request, next_data, [{:next_event, :internal, :prepare}]}
        end

      {:ok, :accept} ->
        complete_run(data)
    end
  end

  defp hook_done(:on_yield, result, data) do
    case result do
      {:ok, :ok} ->
        {:next_state, :awaiting_children, data, [{:next_event, :internal, :await_check}]}

      {:violation, e} ->
        fail_on_violation(data, e)
    end
  end

  defp after_run_continues_max do
    SuperPi.Config.get(:machine_after_run_continues_max, @after_run_continues_max)
  end

  defp turn_steps_max do
    SuperPi.Config.get(:machine_turn_steps_max, @turn_steps_max)
  end

  # Stores the (transformed) user message, the `pi.generation` task and the submission row in one
  # transaction (`Submissions`), then begins the turn at `:preparing_request`. `from` is the
  # submit caller. `Submissions.place_turn/4` holds the lease token in this process after the
  # commit, so a lost lease fences the machine.
  defp start_turn(%__MODULE__{} = data, from, submit_opts, text, media) do
    content_items =
      [%{"type" => "text", "text" => text}] ++
        case media do
          m when is_list(m) -> m
          _ -> []
        end

    case Submissions.place_turn(
           data.conversation_id,
           Keyword.get(submit_opts, :request_id),
           content_items,
           text
         ) do
      {:ok, %{task: running_task}} ->
        Logger.metadata(task_id: running_task.id)

        # The turn span is current in this process until the conversation is idle again.
        turn_span =
          SuperPi.Telemetry.turn_start(
            data.conversation_id,
            running_task.id,
            Keyword.get(submit_opts, :otel_ctx)
          )

        next_data = %__MODULE__{
          data
          | turn_span: turn_span,
            turn_task_id: running_task.id,
            turn_status: :ok,
            active_task_id: running_task.id,
            reply_from: from,
            steer_preempted: false
        }

        Event.publish(
          Event.turn_started(data.conversation_id, running_task.id, Storage.current_seq())
        )

        {:next_state, :preparing_request, next_data, [{:next_event, :internal, :prepare}]}

      # Another machine stored the same request id after the admission check.
      {:duplicate, submission} ->
        {:next_state, :idle, data, [{:reply, from, Submissions.outcome(submission)}]}

      {:error, reason} ->
        {:next_state, :idle, data, [{:reply, from, {:error, {:submit_not_stored, reason}}}]}
    end
  end

  # Starts the tool task of a call that `before_tool` allowed.
  defp start_tool(%__MODULE__{} = data, tc, ctx, validated_args, overwritten_keys) do
    tool_name = Map.get(tc, "name", "unknown")
    tool_id = Map.get(tc, "id", "call_0")

    Event.publish(
      Event.tool_started(
        data.conversation_id,
        data.turn_task_id,
        tool_id,
        tool_name,
        validated_args,
        overwritten_keys
      )
    )

    log_metadata = Logger.metadata()
    otel_ctx = SuperPi.Telemetry.current_ctx()
    tool_executor = data.tool_executor
    extensions = active_extensions(data)

    task =
      SandboxRunner.start_owned(fn ->
        Logger.metadata(log_metadata)
        SuperPi.Telemetry.attach(otel_ctx)

        run_tool_pipeline(
          tool_executor,
          extensions,
          tool_id,
          tool_name,
          validated_args,
          overwritten_keys,
          ctx,
          {log_metadata, otel_ctx}
        )
      end)

    {:keep_state, %__MODULE__{data | active_tool: %{task: task, call: tc}}}
  end

  # Extension runners raise `Extension.Violation` (or `ArgumentError` for a bad config) when a plugin
  # breaks its contract. The machine turns that into a failed turn instead of a crash, and a crash
  # of one conversation never reaches the supervisor budget the others share.
  defp guard_hooks(fun) do
    {:ok, fun.()}
  rescue
    e -> {:violation, e}
  end

  defp publish_violation(%__MODULE__{} = data, exception) do
    Event.publish(
      Event.notice(
        data.conversation_id,
        data.turn_task_id,
        "error",
        Exception.message(exception)
      )
    )
  end

  defp fail_on_violation(%__MODULE__{} = data, exception) do
    publish_violation(data, exception)
    finish_run_with_error(data, exception)
  end

  # Used when a hook fails while tool calls of the assistant message have no result yet.
  defp fail_on_violation_with_open_calls(%__MODULE__{} = data, calls, exception) do
    record_skipped_results(data.conversation_id, calls, @violation_skip_text)
    fail_on_violation(%__MODULE__{data | pending_tool_calls: []}, exception)
  end

  defp finish_run_with_error(%__MODULE__{} = data, reason) do
    if data.active_task_id do
      TaskEngine.fail_task(data.active_task_id, %{"error" => inspect(reason)})
    end

    data = flush_steer_messages(data)

    actions =
      if data.reply_from do
        [{:reply, data.reply_from, {:error, reason}}]
      else
        []
      end

    {:next_state, :idle,
     %__MODULE__{data | active_task_id: nil, reply_from: nil, turn_status: {:error, reason}},
     actions}
  end

  # Runs in the tool task: `wrap_tool` around the sandboxed executor, then `after_tool`. A violation
  # of either hook (see `Extension.Violation`) ends the task. The machine records a crashed tool
  # result and the turn goes on: the plugin cannot reach the machine from there.
  defp run_tool_pipeline(
         tool_executor,
         extensions,
         tool_id,
         tool_name,
         args,
         overwritten_keys,
         ctx,
         {log_metadata, otel_ctx}
       ) do
    core_fn = fn exec_args ->
      case SandboxRunner.run_isolated(fn ->
             Logger.metadata(log_metadata)
             SuperPi.Telemetry.attach(otel_ctx)

             SuperPi.Telemetry.tool_span(tool_name, fn ->
               tool_executor.(tool_name, exec_args, ctx)
             end)
           end) do
        {:ok, %{} = res} ->
          Map.merge(
            %{
              "tool_call_id" => tool_id,
              "name" => tool_name,
              "is_error" => false,
              "output" => "",
              "structured_output" => nil,
              "details" => %{}
            },
            res
          )

        {:error, err} ->
          %{
            "tool_call_id" => tool_id,
            "name" => tool_name,
            "is_error" => true,
            "output" => "Tool execution error: #{inspect(err)}",
            "structured_output" => nil,
            "details" => err
          }
      end
    end

    # A plugin that answers in `wrap_tool` without calling the tool (a question, a permission refusal)
    # returns a result with no ids. The result of every call carries them.
    wrapped_res =
      %{
        "tool_call_id" => tool_id,
        "name" => tool_name,
        "is_error" => false,
        "output" => "",
        "structured_output" => nil,
        "details" => %{}
      }
      |> Map.merge(Extension.run_wrap_tool(extensions, tool_name, args, core_fn, ctx))

    final_res = Extension.run_after_tool(extensions, tool_name, args, wrapped_res, ctx)

    if overwritten_keys != [] do
      notice =
        "[Hook Notice: PreToolUse rewrote tool arguments for keys: #{Enum.join(overwritten_keys, ", ")}]\n"

      Map.update(final_res, "output", notice, &(notice <> to_string(&1)))
    else
      final_res
    end
  end

  # A started call needs a `tool_completed` event, or a client that follows the events sees an open
  # call. Calls that never started (pending, or in `before_tool`) have no start event to close.
  defp publish_cancelled_tool(%__MODULE__{} = data, call) do
    publish_tool_completed(data, %{
      "tool_call_id" => Map.get(call, "id", "call_0"),
      "name" => Map.get(call, "name", "unknown"),
      "is_error" => true,
      "output" => @cancel_tool_text
    })
  end

  defp publish_tool_completed(%__MODULE__{} = data, tool_result) do
    Event.publish(
      Event.tool_completed(
        data.conversation_id,
        data.turn_task_id,
        tool_result["tool_call_id"],
        tool_result["name"],
        Map.get(tool_result, "is_error", false),
        Map.get(tool_result, "output", "")
      )
    )
  end

  # Stores the result, applies its control directive and moves to the next call of the batch.
  defp finish_tool(%__MODULE__{} = data, tool_result) do
    append_tool_result!(data.conversation_id, tool_result)
    control = Map.get(tool_result, "control")
    apply_tool_control_directive(data.conversation_id, control)
    send(self(), :next_tool)

    {:keep_state,
     %__MODULE__{
       capture_await(data, control)
       | completed_tool_results: [tool_result | data.completed_tool_results]
     }}
  end

  # The `await` directive takes effect when the batch ends (`next_after_tools/1`): the other calls of
  # the batch still run. Directives of one batch add up, the last policy wins.
  defp capture_await(%__MODULE__{} = data, %{"await" => %{"task_ids" => ids} = await})
       when is_list(ids) do
    prev = data.await || %{"task_ids" => [], "children" => []}

    %__MODULE__{
      data
      | await: %{
          "task_ids" => Enum.uniq(prev["task_ids"] ++ ids),
          "children" => prev["children"] ++ List.wrap(await["children"]),
          "policy" => await["policy"] || prev["policy"]
        }
    }
  end

  defp capture_await(%__MODULE__{} = data, _control), do: data

  defp next_after_tools(%__MODULE__{await: nil} = data),
    do: {:next_state, :preparing_request, data, [{:next_event, :internal, :prepare}]}

  # The turn parks. `on_yield` plugins are told once, when the batch ends (not when a restarted
  # machine finds the turn already parked).
  defp next_after_tools(%__MODULE__{} = data) do
    info = %{
      conversation_id: data.conversation_id,
      task_id: data.active_task_id,
      task_ids: data.await["task_ids"],
      policy: data.await["policy"]
    }

    {:keep_state,
     start_hook(data, :on_yield, fn ->
       Extension.run_on_yield(active_extensions(data), info, hook_ctx(data))
     end)}
  end

  # --- Subagents ---

  # The turn of a subagent child ended. The worker that runs the child settles its task too; this
  # covers a turn that a restarted machine resumed after the worker's node was lost.
  defp settle_subagent_task(%__MODULE__{turn_task_id: nil}), do: :ok

  defp settle_subagent_task(%__MODULE__{} = data) do
    case Doc.snapshot("conversation", data.conversation_id, "pi.agent") do
      %{"subagentTaskId" => task_id} when is_integer(task_id) ->
        outcome =
          case data.turn_status do
            {:error, reason} -> {:error, reason}
            _ok -> {:ok, SuperPi.Workers.SubagentWorker.final_text(data.last_assistant_message)}
          end

        SuperPi.Workers.SubagentWorker.settle(task_id, outcome)

      _ ->
        :ok
    end
  rescue
    e -> Logger.error("[Machine] could not settle the subagent task: #{Exception.message(e)}")
  end

  # A parent that parks again after a node loss: a child that was running (or was reset by the
  # reconcile of this conversation) and has no machine lost it with its node, and Horde may not have
  # restarted it. Start it; its recovery resumes the turn and settles the task.
  defp revive_subagents(%TaskSchema{state: %{"children" => children}}) do
    children
    |> Enum.map(& &1["task_id"])
    |> TaskEngine.get_tasks()
    |> Enum.reject(&TaskSchema.terminal?/1)
    |> Enum.filter(&(&1.status == "running" or &1.attempt > 0))
    |> Enum.each(fn task ->
      child_id = task.input["child_conversation_id"]

      if is_integer(child_id) and is_nil(SuperPi.Conversation.Locator.whereis(child_id)) do
        SuperPi.Conversation.Locator.ensure_started(
          child_id,
          SuperPi.Workers.SubagentWorker.machine_opts(task.input["role"])
        )
      end
    end)
  end

  defp revive_subagents(_task), do: :ok

  # Cancels the machines of children whose tasks were aborted.
  defp stop_subagents(tasks) do
    Enum.each(tasks, fn task ->
      with child_id when is_integer(child_id) <- task.input["child_conversation_id"],
           pid when is_pid(pid) <- SuperPi.Conversation.Locator.whereis(child_id) do
        cancel(pid)
      end
    end)
  end

  defp await_poll_ms, do: SuperPi.Config.get(:await_poll_ms, 5_000)

  defp await_timeout_ms_max,
    do: SuperPi.Config.get(:machine_await_timeout_ms_max, @await_timeout_ms_max)

  # Decides from the durable task, not from a message: the wake-up may have come before the machine
  # parked (the children were quick), or while no machine ran.
  defp await_check(%__MODULE__{} = data) do
    case TaskEngine.get_task(data.active_task_id) do
      %TaskSchema{status: "waiting"} ->
        if expired?(data.await_deadline_ms) do
          Logger.warning(
            "[Machine] awaiting_children timed out for task #{data.active_task_id} " <>
              "(max #{await_timeout_ms_max()} ms)"
          )

          finish_run_with_error(data, :await_children_timeout)
        else
          {:keep_state_and_data, [{:state_timeout, await_poll_ms(), :await_check}]}
        end

      %TaskSchema{status: status} = task when status in ["pending", "running"] ->
        resume_after_children(data, task)

      _gone_or_ended ->
        finish_run_with_error(data, :task_ended_while_waiting)
    end
  end

  defp resume_after_children(%__MODULE__{} = data, %TaskSchema{} = task) do
    started =
      case task.status do
        "pending" -> task.id |> TaskEngine.start_task(hold: true) |> check_task(task.id, "wake")
        _running -> :ok
      end

    case started do
      :ok ->
        state = task.state || %{}
        children = if data.await, do: data.await["children"], else: state["children"] || []
        results = children |> Enum.map(& &1["task_id"]) |> TaskEngine.get_tasks()

        # `fail_fast`: the parent stopped waiting, so the children still running are stopped.
        if state["failedChildId"], do: stop_subagents(abort_live(results))

        Enum.each(
          TaskEngine.get_tasks(Enum.map(results, & &1.id)),
          &append_subagent_result!(data.conversation_id, &1)
        )

        task.id
        |> TaskEngine.checkpoint_task("resumed_from_children", %{})
        |> check_task(task.id, "resume after children")

        {:next_state, :preparing_request, %__MODULE__{data | await: nil, await_deadline_ms: nil},
         [{:next_event, :internal, :prepare}]}

      {:error, reason} ->
        finish_run_with_error(data, {:task_transition_failed, reason})
    end
  end

  defp abort_live(tasks) do
    live = Enum.reject(tasks, &TaskSchema.terminal?/1)
    Enum.each(live, &TaskEngine.abort_task!(&1.id))
    live
  end

  # A user message, not a tool result: the call has its result (the acknowledgement) and a provider
  # refuses a second result for one call id.
  defp append_subagent_result!(conv_id, %TaskSchema{} = task) do
    role = task.input["role"] || "subagent"
    child = task.input["child_conversation_id"]
    result = task.result || %{}

    text =
      case task.status do
        "completed" -> "Subagent #{role} (conversation #{child}) finished:\n#{result["summary"]}"
        "failed" -> "Subagent #{role} (conversation #{child}) failed: #{result["error"]}"
        status -> "Subagent #{role} (conversation #{child}) did not finish (#{status})."
      end

    Storage.append_entry!(conv_id, "pi.message", %{
      "role" => "user",
      "content" => [%{"type" => "text", "text" => text}],
      "kind" => "subagent_result",
      "child_conversation_id" => child
    })
  end

  # A `pi.message` with role `tool` and the 3 result channels.
  defp append_tool_result!(conv_id, tool_result) do
    Storage.append_entry!(conv_id, "pi.message", %{
      "role" => "tool",
      "tool_call_id" => tool_result["tool_call_id"],
      "name" => tool_result["name"],
      "is_error" => tool_result["is_error"],
      "content" => tool_result["output"],
      "structured_output" => tool_result["structured_output"],
      "details" => tool_result["details"]
    })
  end

  # Every tool call of a stored assistant entry needs a result before the next user entry,
  # or the provider refuses the whole history (Anthropic and OpenAI return 400).
  defp record_skipped_results(conv_id, tool_calls, text) do
    Enum.each(tool_calls, fn tc ->
      append_tool_result!(conv_id, %{
        "tool_call_id" => Map.get(tc, "id") || "unknown",
        "name" => Map.get(tc, "name") || "unknown",
        "is_error" => true,
        "output" => text,
        "structured_output" => nil,
        "details" => %{"skipped" => true}
      })
    end)
  end

  # The assistant entry is stored and not every call has its result: a tool runs, waits for its
  # `before_tool` hook, or waits in the batch.
  defp tool_call_open?(:executing_tools, %__MODULE__{} = data) do
    data.active_tool != nil or data.pending_tool_calls != [] or
      match?(%{next: {:before_tool, _tc, _ctx}}, data.active_hook)
  end

  defp tool_call_open?(_state, _data), do: false

  defp append_write!(conv_id, text) do
    Storage.append_entry!(conv_id, "pi.message", %{
      "role" => "user",
      "content" => [%{"type" => "text", "text" => text}]
    })
  end

  defp flush_deferred_writes(%__MODULE__{deferred_writes: []} = data), do: data

  defp flush_deferred_writes(%__MODULE__{} = data) do
    data.deferred_writes
    |> Enum.reverse()
    |> Enum.each(&append_write!(data.conversation_id, &1))

    %__MODULE__{data | deferred_writes: []}
  end

  defp flush_steer_messages(%__MODULE__{} = data) do
    data = flush_deferred_writes(data)
    store_steer_messages(data)
  end

  defp store_steer_messages(%__MODULE__{steer_messages: []} = data),
    do: %__MODULE__{data | steer_preempted: false}

  defp store_steer_messages(%__MODULE__{} = data) do
    data.steer_messages
    |> Enum.reverse()
    |> Enum.each(fn text ->
      Storage.append_entry!(data.conversation_id, "pi.message", %{
        "role" => "user",
        "content" => [%{"type" => "text", "text" => text}],
        "steer" => true
      })
    end)

    %__MODULE__{data | steer_messages: [], steer_preempted: false}
  end

  # A refused task transition is logged, never ignored: a task left in the wrong state is
  # resumed or replayed later (Kanban Task 52).
  defp check_task({:ok, _task}, _task_id, _what), do: :ok
  defp check_task(%TaskSchema{}, _task_id, _what), do: :ok

  defp check_task({:error, reason}, task_id, what) do
    Logger.error("[Machine] task #{task_id}: #{what} refused: #{inspect(reason)}")
    {:error, reason}
  end

  defp shutdown_task(%Task{} = task) do
    Task.shutdown(task, :brutal_kill)
  rescue
    _ -> :ok
  end

  defp shutdown_task(_), do: :ok

  defp apply_tool_control_directive(_conv_id, nil), do: :ok

  defp apply_tool_control_directive(conv_id, %{} = control) do
    if is_list(control["add_tools"]) do
      agent = Doc.snapshot("conversation", conv_id, "pi.agent") || %{}
      existing = Map.get(agent, "tools", [])
      merged = Enum.uniq_by(existing ++ control["add_tools"], &Map.get(&1, "name"))
      Storage.configure_agent!(conv_id, %{"tools" => merged})
    end

    if is_map(control["handoff"]) do
      Storage.configure_agent!(conv_id, control["handoff"])
    end

    :ok
  end

  defp find_compaction_cutoff_id([]), do: nil

  defp find_compaction_cutoff_id(visible) do
    List.last(visible).id
  end

  defp publish_live_state(%__MODULE__{conversation_id: conv_id} = data, status) do
    DeferredFlusher.stage_deferred("conversation", conv_id, "pi.live", %{
      "status" => status,
      "updatedAt" => Clock.system_ms()
    })

    Phoenix.PubSub.broadcast(
      SuperPi.PubSub,
      "conversation:#{conv_id}",
      {:conversation_state, conv_id, status}
    )

    Event.publish(Event.state_changed(conv_id, data.turn_task_id, status))
  end

  # The end of a turn is announced once, when the machine is idle again. `turn_status` says how it
  # ended. A conversation that never ran a turn (a manual compaction, a start-up) has no turn id.
  defp publish_turn_end(%__MODULE__{turn_task_id: nil}), do: :ok

  defp publish_turn_end(
         %__MODULE__{conversation_id: conv_id, turn_task_id: turn_id, turn_status: status} = data
       ) do
    seq = Storage.current_seq()

    event =
      case status do
        {:error, :cancelled} -> Event.turn_cancelled(conv_id, turn_id, seq)
        {:error, reason} -> Event.turn_error(conv_id, turn_id, reason, seq)
        _ok -> Event.turn_completed(conv_id, turn_id, data.last_assistant_message, seq)
      end

    Event.publish(event)
  end

  defp hook_ctx(data) do
    agent = Doc.snapshot("conversation", data.conversation_id, "pi.agent") || %{}
    ws_paths = Map.get(agent, "workspacePaths") || []
    ws_root = List.first(ws_paths) || File.cwd!()

    %{
      conversation_id: data.conversation_id,
      extensions: data.extensions,
      active_task_id: data.active_task_id,
      workspace_root: ws_root,
      turn_id: data.turn_task_id,
      emit_event: fn ev ->
        Event.publish(Event.from_extension(data.conversation_id, data.turn_task_id, ev))
      end
    }
  end

  # The call ended. Its deadline timer is no longer needed. A real timer is cancelled. A timer of
  # the virtual clock has no process to cancel, and its message finds no matching task.
  defp clear_llm_call(%__MODULE__{llm_deadline_timer: timer} = data) do
    if is_reference(timer), do: Process.cancel_timer(timer)
    %__MODULE__{data | active_llm_task: nil, llm_deadline_timer: nil}
  end

  defp llm_call_deadline_ms, do: SuperPi.Config.get(:llm_call_deadline_ms, 600_000)

  defp default_llm_responder(payload, ctx) do
    model = to_string(Map.get(payload, :model, ""))
    conv_id = Map.get(ctx, :conversation_id)

    case SuperPi.AI.Providers.resolve(model) do
      {:ok, provider, effective_model} ->
        provider.generate(Map.put(payload, :model, effective_model),
          on_delta: &publish_delta(conv_id, Map.get(ctx, :turn_id), &1),
          attempt: Map.get(ctx, :llm_retries, 0)
        )

      {:error, reason} ->
        {:error, SuperPi.AI.Providers.format_error(reason)}
    end
  end

  defp publish_delta(conv_id, turn_id, event) do
    case event do
      {:text_delta, %{index: idx, delta: delta}} ->
        Event.publish(Event.text_delta(conv_id, turn_id, idx, delta))

      {:text_delta, idx, delta} ->
        Event.publish(Event.text_delta(conv_id, turn_id, idx, delta))

      {:thinking_delta, %{index: idx, delta: delta}} ->
        Event.publish(Event.thinking_delta(conv_id, turn_id, idx, delta))

      {:thinking_delta, idx, delta} ->
        Event.publish(Event.thinking_delta(conv_id, turn_id, idx, delta))

      {:toolcall_delta, %{index: idx, raw_json_delta: delta, partial_args: args} = d} ->
        # `id` and `name` let a renderer announce the call before `tool_started`.
        Event.publish(
          Event.toolcall_delta(conv_id, turn_id, idx, delta, args,
            id: Map.get(d, :id),
            name: Map.get(d, :name)
          )
        )

      {:toolcall_delta, idx, delta, args} ->
        Event.publish(Event.toolcall_delta(conv_id, turn_id, idx, delta, args))

      _ ->
        :ok
    end
  end

  defp default_tool_executor(tool_name, args, ctx) do
    SuperPi.Tools.execute(tool_name, args, ctx)
  end

  defp record_usage!(conversation_id, usage) when is_map(usage) do
    in_tok = Map.get(usage, "input_tokens") || Map.get(usage, :input_tokens) || 0
    out_tok = Map.get(usage, "output_tokens") || Map.get(usage, :output_tokens) || 0

    Storage.commit(
      fn seq ->
        # Read inside the transaction, from the database, so concurrent writers add up.
        current =
          SuperPi.Durable.Doc.snapshot_for_update("conversation", conversation_id, "pi.usage") ||
            %{}

        cur_in = Map.get(current, "inputTokens", 0)
        cur_out = Map.get(current, "outputTokens", 0)

        updated = %{
          "inputTokens" => cur_in + in_tok,
          "outputTokens" => cur_out + out_tok,
          "lastTurnInputTokens" => in_tok,
          "lastTurnOutputTokens" => out_tok,
          "updatedAt" => Clock.system_ms()
        }

        SuperPi.Durable.Doc.put_doc("conversation", conversation_id, "pi.usage", updated, seq)
        updated
      end,
      drain: {:conversation, conversation_id}
    )
    |> case do
      {:ok, updated} when is_map(updated) -> {:ok, usage_totals(updated, in_tok, out_tok)}
      %{} = updated -> {:ok, usage_totals(updated, in_tok, out_tok)}
      _ -> :error
    end
  rescue
    _ -> :error
  end

  defp usage_totals(updated, in_tok, out_tok) do
    %{
      "input_tokens" => in_tok,
      "output_tokens" => out_tok,
      "total_input_tokens" => updated["inputTokens"],
      "total_output_tokens" => updated["outputTokens"]
    }
  end
end
