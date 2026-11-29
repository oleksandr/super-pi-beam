defmodule SuperPi.TestSupport.MachineModel do
  @moduledoc """
  A reference model and a driver for the stateful test of `SuperPi.Conversation.Machine` (T21).

  The test generates lists of commands, runs each one against a real machine and keeps a naive
  model next to it. The model knows only:

    * the submissions that the machine accepted, and the ones that settled (got a reply),
    * the one running turn: what it waits for (the model, a tool, a child) and the open tool calls,
    * the expected state class: idle or busy.

  ## Commands

  `{:submit, :queue | :steer | :write}`, `:cancel`, `:compact`, `{:llm_step, step}`,
  `:tool_result`, `:kill_machine`, `{:advance_clock, ms}`, `:child_settles`. A step is
  `:text`, `{:tools, specs}` (specs: `:ledger`, and `:spawn` as the last one), `:error` or
  `{:retry, ms}`. `concretize/2` gives each submit an id and each ledger call a key.

  ## Quiescence

  After a command, the driver waits until the machine blocks on something that only the test
  can give: idle, a model request (`Controller`), a tool that waits for `:tool_result`, or a
  child that waits for `:child_settles`. It never sleeps for a fixed time. Then it checks that the
  state class and the set of settled submissions equal the model's.

  ## Not modelled

  The model does not follow the time of a provider backoff. A `{:retry, ms}` step uses a delay of
  a few real milliseconds (the machine waits with a real `state_timeout`), and the model goes
  straight on to the next request.
  """

  import Ecto.Query, only: [from: 2]

  alias SuperPi.Conversation.{Locator, Machine}
  alias SuperPi.Durable.{Context, TaskEngine}
  alias SuperPi.Testing.{Clock, Events, Invariants, LedgerTool, Wait}

  @llm_deadline_ms 600_000
  @max_retries 3
  # The provider asks for this backoff in a `{:retry, :long}` step. The machine times it with a
  # real `state_timeout`, so the test never waits for it.
  @long_backoff_ms 60_000

  @type step ::
          :text
          | {:tools, [:ledger | :spawn | {:ledger, String.t()}]}
          | :error
          | {:retry, pos_integer() | :long}
  @type command ::
          {:submit, :queue | :steer | :write}
          | :cancel
          | :compact
          | {:llm_step, step()}
          | :tool_result
          | :kill_machine
          | {:advance_clock, pos_integer()}
          | :child_settles

  # --- The pure model ---------------------------------------------------------------------------

  defmodule Model do
    @moduledoc "The reference model. Pure: `apply_command/2` returns a new model."

    defstruct next_id: 1,
              next_key: 1,
              # nil when idle, else %{phase, caller, steered, retries, waited, tools, awaiting}.
              turn: nil,
              # Postponed operations in arrival order: {:queue | :steer | :compact, id}.
              pending: [],
              # Model steps that no request has taken yet.
              llm: [],
              # How many steps the model has consumed. The machine must have taken as many.
              consumed: 0,
              # Virtual time in ms since the start of the run.
              clock: 0,
              accepted: %{},
              settled: %{}

    @type t :: %__MODULE__{}
  end

  @doc "A model of an idle conversation."
  @spec new() :: Model.t()
  def new, do: %Model{}

  @doc """
  Gives a generated command its ids: `{:submit, mode}` becomes `{:submit, mode, id}`, and the
  `:ledger` specs of a step get unique keys.
  """
  @spec concretize(Model.t(), command()) :: {Model.t(), tuple() | atom()}
  def concretize(%Model{} = m, {:submit, mode}),
    do: {%{m | next_id: m.next_id + 1}, {:submit, mode, m.next_id}}

  def concretize(%Model{} = m, :compact),
    do: {%{m | next_id: m.next_id + 1}, {:compact, m.next_id}}

  def concretize(%Model{} = m, {:llm_step, {:tools, specs}}) do
    {specs, m} =
      Enum.map_reduce(specs, m, fn
        :ledger, acc -> {{:ledger, "k#{acc.next_key}"}, %{acc | next_key: acc.next_key + 1}}
        other, acc -> {other, acc}
      end)

    {m, {:llm_step, {:tools, specs}}}
  end

  def concretize(%Model{} = m, command), do: {m, command}

  @doc "Applies a concrete command to the model."
  @spec apply_command(Model.t(), tuple() | atom()) :: Model.t()
  def apply_command(%Model{} = m, {:submit, :write, id}), do: settle(accept(m, id), id, :write)

  def apply_command(%Model{turn: nil} = m, {:submit, mode, id}) when mode in [:queue, :steer],
    do: m |> accept(id) |> start_turn(id) |> normalize()

  def apply_command(%Model{turn: %{phase: phase}} = m, {:submit, :steer, id})
      when phase == :llm or (is_tuple(phase) and elem(phase, 0) == :tools),
      do: m |> accept(id) |> settle(id, :steered) |> steer()

  # A steer wakes a sleeping turn at once. Its text is stored and the next request starts.
  def apply_command(%Model{turn: %{phase: {:sleeping, _}}} = m, {:submit, :steer, id}) do
    m
    |> accept(id)
    |> settle(id, :steered)
    |> put_turn(phase: :llm, steered: false, waited: 0)
    |> normalize()
  end

  def apply_command(%Model{} = m, {:submit, mode, id}) when mode in [:queue, :steer],
    do: m |> accept(id) |> postpone({mode, id})

  def apply_command(%Model{turn: nil} = m, {:compact, id}),
    do: m |> accept(id) |> settle(id, :compact)

  def apply_command(%Model{turn: %{phase: :children}} = m, {:compact, id}),
    do: m |> accept(id) |> settle(id, :compact)

  def apply_command(%Model{} = m, {:compact, id}), do: m |> accept(id) |> postpone({:compact, id})

  def apply_command(%Model{turn: nil} = m, :cancel), do: m

  def apply_command(%Model{turn: turn} = m, :cancel) do
    m |> settle_caller(turn.caller, :cancelled) |> Map.put(:turn, nil) |> normalize()
  end

  def apply_command(%Model{} = m, {:llm_step, step}), do: normalize(%{m | llm: m.llm ++ [step]})

  def apply_command(%Model{turn: %{phase: {:tools, [{:ledger, _} | rest]}}} = m, :tool_result) do
    m |> put_turn(phase: {:tools, rest}) |> next_tool() |> normalize()
  end

  def apply_command(%Model{} = m, :tool_result), do: m

  def apply_command(%Model{turn: nil} = m, :kill_machine), do: m

  # The killed machine takes its postponed calls and the caller of the turn with it. The turn is
  # resumed from the database with no caller, at a new model request. A call that the dead model
  # request held counts as one more retry (`restored_retries/1` in the machine).
  def apply_command(%Model{turn: turn} = m, :kill_machine) do
    m =
      Enum.reduce(m.pending, settle_caller(m, turn.caller, :exit), fn {_kind, id}, acc ->
        settle(acc, id, :exit)
      end)

    retries = if turn.phase == :llm, do: turn.retries + 1, else: turn.retries

    resumed =
      case turn.phase do
        :children ->
          %{turn | caller: nil, steered: false, retries: retries}

        # Only a restart after the due time resumes a sleeping turn (see `sleeping_stuck?/1`).
        {:sleeping, _due} ->
          %{turn | caller: nil, phase: :llm, steered: false, waited: 0}

        _ ->
          %{
            turn
            | caller: nil,
              phase: :llm,
              steered: false,
              retries: retries,
              waited: 0,
              tools: [],
              awaiting: false
          }
      end

    normalize(%{m | pending: [], turn: resumed})
  end

  def apply_command(%Model{turn: %{phase: :llm} = turn} = m, {:advance_clock, ms}) do
    waited = turn.waited + ms
    m = %{m | clock: m.clock + ms}

    if waited >= @llm_deadline_ms do
      m |> settle_caller(turn.caller, :error) |> Map.put(:turn, nil) |> normalize()
    else
      put_turn(m, waited: waited)
    end
  end

  def apply_command(%Model{} = m, {:advance_clock, ms}), do: %{m | clock: m.clock + ms}

  def apply_command(%Model{turn: %{phase: :children}} = m, :child_settles) do
    normalize(put_turn(m, phase: :llm, waited: 0, steered: false, awaiting: false))
  end

  def apply_command(%Model{} = m, :child_settles), do: m

  @doc """
  What the machine must wait for, given the model: `:idle`, `:llm`, `{:tool, key}` or `:children`.
  """
  @spec expectation(Model.t()) :: :idle | :llm | {:tool, String.t()} | :children
  def expectation(%Model{turn: nil}), do: :idle
  def expectation(%Model{turn: %{phase: :llm}}), do: :llm
  def expectation(%Model{turn: %{phase: :children}}), do: :children
  def expectation(%Model{turn: %{phase: {:sleeping, _}}}), do: :sleeping
  def expectation(%Model{turn: %{phase: {:tools, [{:ledger, key} | _]}}}), do: {:tool, key}

  @doc """
  Whether a restart now would leave the turn stuck: the turn sleeps in a long backoff whose due
  time has not come. The new machine does not re-arm the timer and waits for the Oban wake job
  (known defect `:sleeping_turn_not_resumed_after_kill`).
  """
  @spec sleeping_stuck?(Model.t()) :: boolean()
  def sleeping_stuck?(%Model{turn: %{phase: {:sleeping, due}}, clock: clock}), do: clock < due
  def sleeping_stuck?(%Model{}), do: false

  @doc "The expected state class."
  @spec state_class(Model.t()) :: :idle | :busy
  def state_class(%Model{turn: nil}), do: :idle
  def state_class(%Model{}), do: :busy

  @doc "The machine state that goes with `expectation/1`."
  @spec expected_state(Model.t()) :: atom()
  def expected_state(%Model{} = m) do
    case expectation(m) do
      :idle -> :idle
      :llm -> :streaming_llm
      :sleeping -> :sleeping_backoff
      {:tool, _} -> :executing_tools
      :children -> :awaiting_children
    end
  end

  @doc "The next command that moves a busy model towards idle."
  @spec drain_command(Model.t()) :: command() | nil
  def drain_command(%Model{turn: nil}), do: nil
  def drain_command(%Model{turn: %{phase: :llm}}), do: {:llm_step, :text}
  def drain_command(%Model{turn: %{phase: :children}}), do: :child_settles
  def drain_command(%Model{turn: %{phase: {:sleeping, _}}}), do: :cancel
  def drain_command(%Model{turn: %{phase: {:tools, _}}}), do: :tool_result

  # --- Model internals

  defp accept(m, id), do: %{m | accepted: Map.put(m.accepted, id, true)}

  defp settle(m, id, kind), do: %{m | settled: Map.put(m.settled, id, kind)}

  defp settle_caller(m, nil, _kind), do: m
  defp settle_caller(m, id, kind), do: settle(m, id, kind)

  defp postpone(m, op), do: %{m | pending: m.pending ++ [op]}

  defp put_turn(%Model{turn: turn} = m, changes),
    do: %{m | turn: Map.merge(turn, Map.new(changes))}

  defp start_turn(m, id) do
    turn = %{
      phase: :llm,
      caller: id,
      steered: false,
      retries: 0,
      waited: 0,
      tools: [],
      awaiting: false
    }

    %{m | turn: turn}
  end

  # A steer reached a streaming or executing turn: the running step ends, then a new request starts.
  defp steer(m), do: put_turn(m, steered: true)

  # Replays the postponed operations and consumes model steps until the model waits for the test.
  defp normalize(%Model{turn: nil, pending: []} = m), do: m

  defp normalize(%Model{turn: nil, pending: [{:compact, id} | rest]} = m),
    do: normalize(settle(%{m | pending: rest}, id, :compact))

  defp normalize(%Model{turn: nil, pending: [{_mode, id} | rest]} = m),
    do: normalize(start_turn(%{m | pending: rest}, id))

  defp normalize(%Model{turn: %{phase: :llm}} = m) do
    m = absorb_steers(m)

    case m.llm do
      [] ->
        m

      [step | rest] ->
        %{m | llm: rest, consumed: m.consumed + 1} |> consume(step) |> normalize()
    end
  end

  # A parked turn has no open tool call, so a postponed compaction runs when the machine parks.
  defp normalize(%Model{turn: %{phase: {:sleeping, _due}}} = m), do: m

  defp normalize(%Model{turn: %{phase: :children}} = m) do
    {compacts, rest} = Enum.split_with(m.pending, &match?({:compact, _}, &1))

    Enum.reduce(compacts, %{m | pending: rest}, fn {:compact, id}, acc ->
      settle(acc, id, :compact)
    end)
  end

  defp normalize(%Model{turn: %{phase: {:tools, _}}} = m),
    do: m |> absorb_steers() |> tools_state()

  # A postponed steer is replayed in the next streaming or executing state and absorbed there.
  defp absorb_steers(%Model{pending: pending} = m) do
    {steers, rest} = Enum.split_with(pending, &match?({:steer, _}, &1))

    m =
      Enum.reduce(steers, %{m | pending: rest}, fn {:steer, id}, acc ->
        settle(acc, id, :steered)
      end)

    if steers == [], do: m, else: steer(m)
  end

  defp tools_state(%Model{turn: %{phase: {:tools, [{:ledger, _} | _]}}} = m), do: m
  defp tools_state(%Model{} = m), do: m |> next_tool() |> normalize()

  defp consume(%Model{turn: turn} = m, :text) do
    cond do
      turn.steered -> put_turn(m, steered: false, retries: 0, waited: 0)
      true -> m |> settle_caller(turn.caller, :ok_turn) |> Map.put(:turn, nil)
    end
  end

  defp consume(%Model{turn: turn} = m, {:tools, specs}) do
    if turn.steered,
      do: put_turn(m, steered: false, retries: 0, waited: 0),
      else: put_turn(m, phase: {:tools, specs}, retries: 0, awaiting: false)
  end

  defp consume(%Model{turn: turn} = m, :error),
    do: m |> settle_caller(turn.caller, :error) |> Map.put(:turn, nil)

  # A short backoff ends by itself, so the model goes straight on to the next request. A long one
  # keeps the machine in `:sleeping_backoff` until a steer, a cancel or a restart after the due time.
  defp consume(%Model{turn: turn} = m, {:retry, ms}) do
    cond do
      turn.retries >= @max_retries ->
        m |> settle_caller(turn.caller, :error) |> Map.put(:turn, nil)

      ms == :long ->
        put_turn(m, phase: {:sleeping, m.clock + @long_backoff_ms}, retries: turn.retries + 1)

      true ->
        put_turn(m, retries: turn.retries + 1, waited: 0)
    end
  end

  # Runs the tools that do not block, skips the rest of the batch after a steer, and ends the batch.
  defp next_tool(%Model{turn: %{phase: {:tools, specs}, steered: steered}} = m) do
    case specs do
      _ when steered -> end_batch(m)
      [] -> end_batch(m)
      [{:ledger, _} | _] -> m
      [:spawn | rest] -> m |> put_turn(phase: {:tools, rest}, awaiting: true) |> next_tool()
    end
  end

  defp end_batch(%Model{turn: %{awaiting: true}} = m),
    do: put_turn(m, phase: :children, steered: false)

  defp end_batch(%Model{} = m), do: put_turn(m, phase: :llm, steered: false, waited: 0)

  # --- The test kit -----------------------------------------------------------------------------

  defmodule Controller do
    @moduledoc """
    Plays the model provider and holds the tools. The machine's `llm_responder` calls `request/1`,
    which blocks until the test pushes a step. A ledger tool that waits for `:tool_result` reports
    to this process.
    """
    use GenServer

    @spec start_link(keyword()) :: GenServer.on_start()
    def start_link(_opts \\ []), do: GenServer.start_link(__MODULE__, nil)

    @doc "Called by the responder. Blocks until a step is available."
    @spec request(pid()) :: term()
    def request(ctrl), do: GenServer.call(ctrl, {:request, self()}, :infinity)

    @doc "Hands a step to the waiting request, or queues it."
    @spec push(pid(), term()) :: :ok
    def push(ctrl, step), do: GenServer.call(ctrl, {:push, step})

    @doc "Whether a model request waits for a step."
    @spec waiting?(pid()) :: boolean()
    def waiting?(ctrl), do: GenServer.call(ctrl, :waiting?)

    @doc "How many steps the machine has taken so far."
    @spec served(pid()) :: non_neg_integer()
    def served(ctrl), do: GenServer.call(ctrl, :served)

    @doc "The key of the ledger tool that waits to be released, or nil."
    @spec blocked_key(pid()) :: String.t() | nil
    def blocked_key(ctrl), do: GenServer.call(ctrl, :blocked_key)

    @doc "Releases the blocked tool of `key`."
    @spec release(pid(), String.t()) :: :ok | :none
    def release(ctrl, key), do: GenServer.call(ctrl, {:release, key})

    @doc "Ends the waiting requests and the blocked tools (the machine died). Keeps queued steps."
    @spec drop(pid()) :: :ok
    def drop(ctrl), do: GenServer.call(ctrl, :drop)

    @impl true
    def init(_), do: {:ok, %{queue: [], waiters: [], blocked: %{}, calls: 0, served: 0}}

    @impl true
    def handle_call({:request, pid}, from, state) do
      ref = Process.monitor(pid)

      case state.queue do
        [step | rest] ->
          Process.demonitor(ref, [:flush])
          {result, state} = serve(step, %{state | queue: rest})
          {:reply, result, state}

        [] ->
          {:noreply, %{state | waiters: state.waiters ++ [{from, pid, ref}]}}
      end
    end

    def handle_call({:push, step}, _from, %{waiters: [{from, _pid, ref} | rest]} = state) do
      Process.demonitor(ref, [:flush])
      {result, state} = serve(step, %{state | waiters: rest})
      GenServer.reply(from, result)
      {:reply, :ok, state}
    end

    def handle_call({:push, step}, _from, state),
      do: {:reply, :ok, %{state | queue: state.queue ++ [step]}}

    def handle_call(:waiting?, _from, state), do: {:reply, state.waiters != [], state}
    def handle_call(:served, _from, state), do: {:reply, state.served, state}

    def handle_call(:blocked_key, _from, state) do
      key = state.blocked |> Map.keys() |> Enum.sort() |> List.first()
      {:reply, key, state}
    end

    def handle_call({:release, key}, _from, state) do
      case Map.pop(state.blocked, key) do
        {nil, _} ->
          {:reply, :none, state}

        {{pid, ref}, blocked} ->
          Process.demonitor(ref, [:flush])
          send(pid, :release)
          {:reply, :ok, %{state | blocked: blocked}}
      end
    end

    def handle_call(:drop, _from, state) do
      Enum.each(state.waiters, fn {_from, pid, ref} -> kill(pid, ref) end)
      Enum.each(state.blocked, fn {_key, {pid, ref}} -> kill(pid, ref) end)
      {:reply, :ok, %{state | waiters: [], blocked: %{}}}
    end

    @impl true
    def handle_info({:ledger_blocked, :after_effect, key, tool_pid}, state) do
      ref = Process.monitor(tool_pid)
      {:noreply, %{state | blocked: Map.put(state.blocked, key, {tool_pid, ref})}}
    end

    # A request or a tool that ended on its own (cancel, the call deadline): forget it.
    def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
      waiters = Enum.reject(state.waiters, fn {_from, _pid, r} -> r == ref end)
      blocked = Map.reject(state.blocked, fn {_key, {_pid, r}} -> r == ref end)
      {:noreply, %{state | waiters: waiters, blocked: blocked}}
    end

    def handle_info(_other, state), do: {:noreply, state}

    defp kill(pid, ref) do
      Process.demonitor(ref, [:flush])
      Process.exit(pid, :kill)
    end

    defp serve(step, state), do: to_result(step, %{state | served: state.served + 1})

    defp to_result(:text, state), do: {{:ok, assistant([text("ok")])}, state}
    defp to_result(:error, state), do: {{:error, :model_failure}, state}
    defp to_result({:retry, :long}, state), do: {{:retry_after, 60_000}, state}
    defp to_result({:retry, ms}, state), do: {{:retry_after, ms}, state}

    defp to_result({:tools, specs}, state) do
      {parts, state} =
        Enum.map_reduce(specs, state, fn spec, acc ->
          n = acc.calls + 1

          {name, args} =
            case spec do
              {:ledger, key} -> {LedgerTool.tool_name(), %{"key" => key}}
              :spawn -> {"model_spawn", %{}}
            end

          {%{"type" => "tool_call", "id" => "call_#{n}", "name" => name, "arguments" => args},
           %{acc | calls: n}}
        end)

      {{:ok, assistant(parts)}, state}
    end

    defp text(t), do: %{"type" => "text", "text" => t}
    defp assistant(content), do: %{"role" => "assistant", "content" => content}
  end

  defmodule SpawnTool do
    @moduledoc """
    Test plugin with the tool `model_spawn`. It starts a child task of the running turn, parks the
    turn on it (the way `delegate_subagent` does) and returns the `await` directive. The turn waits
    in `:awaiting_children` until the test settles the child.
    """
    use SuperPi.Extension

    @tool_spec %{
      "name" => "model_spawn",
      "effects" => ["state_write"],
      "description" => "Starts a child task and waits for it.",
      "parameters" => %{"type" => "object", "properties" => %{}}
    }

    @impl true
    def before_agent_start(agent_cfg, _ctx) do
      tools = Map.get(agent_cfg, "tools") || []

      if Enum.any?(tools, &(&1["name"] == "model_spawn")),
        do: {:ok, agent_cfg},
        else: {:ok, Map.put(agent_cfg, "tools", tools ++ [@tool_spec])}
    end

    @impl true
    def wrap_tool("model_spawn", _args, _next, ctx) do
      parent = ctx.active_task_id

      {:ok, child} =
        TaskEngine.create_task(ctx.conversation_id, "pi.subagent", %{"role" => "model"},
          owner_task_id: parent
        )

      children = [%{"task_id" => child.id, "role" => "model"}]

      TaskEngine.wait_for_children(parent, [child.id], "all_settled",
        phase: "awaiting_children",
        state: %{"children" => children}
      )

      %{
        "output" => "Started a child. End your step now.",
        "structured_output" => nil,
        "details" => %{},
        "is_error" => false,
        "control" => %{
          "await" => %{
            "task_ids" => [child.id],
            "policy" => "all_settled",
            "children" => children
          }
        }
      }
    end

    def wrap_tool(_name, args, next, _ctx), do: next.(args)
  end

  # --- The driver -------------------------------------------------------------------------------

  defmodule World do
    @moduledoc false
    defstruct [
      :conversation_id,
      :ctrl,
      :ledger,
      :events,
      :pid,
      model: nil,
      # request id of `:gen_statem.send_request/2` => submission id
      requests: %{},
      observed: %{},
      kills: [],
      known_defects: [],
      trace: []
    ]
  end

  @doc """
  Runs `commands` against a fresh conversation and its machine, then drains the turn, and checks
  the end conditions. Raises `ExUnit.AssertionError` on the first disagreement, with the commands
  that ran so far. Returns `%{states: ..., kills: ..., commands: ...}`: the machine
  states that the run reached (from the `state_changed` events).

  Option `:known_defects` lists the defects that the run tolerates (default: all of
  `known_defects/0`). The `:known_bug` tests pass `[]` to see the defect.
  """
  @spec run([command()], keyword()) :: %{
          states: MapSet.t(String.t()),
          kills: non_neg_integer(),
          commands: non_neg_integer()
        }
  def run(commands, opts \\ []) do
    previous = Process.get({__MODULE__, :trace})

    world =
      try do
        %{start_world() | known_defects: Keyword.get(opts, :known_defects, known_defects())}
      catch
        # A process of an earlier run broke the shared database connection.
        :exit, reason ->
          IO.puts("\nthe run before this one: #{inspect(previous)}")
          exit(reason)
      end

    Process.put({__MODULE__, :trace}, [])

    try do
      world = Enum.reduce(commands, world, &execute/2)
      world = drain(world)
      finish(world)
    after
      stop_world(world)
    end
  end

  @doc """
  The defects that the model test found and does not fix. The property tolerates them, each one
  has a `:known_bug` test.

    * `:cancel_leaves_tool_open` - a `cancel` while a tool runs ends the turn without a
      `tool_completed` event for that tool, so the event grammar sees an unfinished tool.
    * `:write_splits_tool_pair` - a `:write` submit while a tool runs stores a user entry between
      the assistant tool call and its result. A later manual compaction can then cut at that
      entry and leave a tool result without its call. The driver does not send a `:write` while
      a tool call is open.
    * `:sleeping_turn_not_resumed_after_kill` - a machine that restarts while its turn sleeps in a
      backoff that is not due goes idle and leaves the turn to its Oban wake job (7.11 of the
      plan). The driver does not kill a machine in that state.
  """
  @spec known_defects() :: [atom()]
  def known_defects do
    [:cancel_leaves_tool_open, :write_splits_tool_pair, :sleeping_turn_not_resumed_after_kill]
  end

  defp start_world do
    conv = SuperPi.Durable.Storage.create_conversation!(agent: %{"model" => "m"})
    {:ok, ctrl} = Controller.start_link()

    world = %World{
      conversation_id: conv.id,
      ctrl: ctrl,
      ledger: LedgerTool.new(),
      events: Events.capture(conv.id),
      model: new()
    }

    start_machine(world)
  end

  defp start_machine(%World{} = w) do
    ctrl = w.ctrl

    opts = [
      extensions: [
        LedgerTool.extension(w.ledger, block: {:after_effect, ctrl}),
        SpawnTool
      ],
      llm_responder: fn _payload, _ctx -> Controller.request(ctrl) end
    ]

    {:ok, pid} =
      Locator.ensure_started(w.conversation_id, opts, restart: :temporary, supervision: :local)

    Clock.allow(pid)
    # The machine starts in `:recovering`, and resumes a turn that a kill interrupted.
    expectation = expectation(w.model)
    w = %World{w | pid: pid}
    await_quiet(w, expectation)
    w
  end

  # The machine stops between two events (a plain `exit` signal could end it in the middle of a
  # transaction and break the shared database connection for every later run).
  defp stop_world(%World{} = w) do
    case Locator.whereis(w.conversation_id) do
      pid when is_pid(pid) -> :gen_statem.stop(pid, :normal, 10_000)
      nil -> :ok
    end

    GenServer.stop(w.ctrl)
    GenServer.stop(w.events.pid)
    SuperPi.Testing.Sandbox.await_quiet()
  catch
    :exit, _ -> :ok
  end

  # The driver leaves out two commands while their known defects are tolerated (see
  # `known_defects/0`): a passive write while a tool call has no result yet, and a kill while a turn
  # sleeps in a backoff that is not due.
  defp execute(command, %World{} = w) do
    if skipped?(command, w), do: w, else: do_execute(command, w)
  end

  defp skipped?({:submit, :write}, %World{model: %Model{turn: %{phase: {:tools, _}}}} = w),
    do: :write_splits_tool_pair in w.known_defects

  defp skipped?(:kill_machine, %World{model: model} = w),
    do: :sleeping_turn_not_resumed_after_kill in w.known_defects and sleeping_stuck?(model)

  defp skipped?(_command, _world), do: false

  defp do_execute(command, %World{} = w) do
    {model, concrete} = concretize(w.model, command)
    w = %World{w | model: model, trace: w.trace ++ [concrete]}
    Process.put({__MODULE__, :trace}, w.trace)
    %World{} = w = perform(concrete, w)
    w = %World{w | model: apply_command(w.model, concrete)}
    check(w, concrete)
  end

  # --- Performing a command on the machine

  defp perform({:submit, mode, id}, %World{} = w) do
    request = {:submit_request, nil, mode, "message #{id}", [mode: mode, timeout: :infinity]}
    send_request(w, id, request)
  end

  defp perform({:compact, id}, %World{} = w), do: send_request(w, id, {:compact, []})
  defp perform(:cancel, %World{} = w), do: Machine.cancel(w.pid) && w
  defp perform({:llm_step, step}, %World{} = w), do: Controller.push(w.ctrl, step) && w

  defp perform(:tool_result, %World{} = w) do
    with {:tools, [{:ledger, key} | _]} <- phase(w.model) do
      :ok =
        Wait.eventually(fn -> Controller.blocked_key(w.ctrl) == key and :ok end,
          interval: 1,
          message: "tool #{key} to block"
        )

      :ok = Controller.release(w.ctrl, key)
    end

    w
  end

  defp perform({:advance_clock, ms}, %World{} = w), do: Clock.advance(ms) && w

  defp perform(:child_settles, %World{} = w) do
    if phase(w.model) == :children do
      parent = TaskEngine.next_waiting_generation(w.conversation_id)
      [child] = TaskEngine.live_children(parent.id)
      {:ok, _} = TaskEngine.start_task(child.id)
      TaskEngine.complete_task(child.id, %{"summary" => "done"})
    end

    w
  end

  defp perform(:kill_machine, %World{} = w) do
    log_size = length(Events.log(w.events))
    pid = w.pid
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)

    receive do
      {:DOWN, ^ref, :process, ^pid, _} -> :ok
    after
      5_000 -> raise "the machine did not stop"
    end

    Wait.eventually(fn -> Locator.whereis(w.conversation_id) == nil end, interval: 1)
    Controller.drop(w.ctrl)
    %World{w | kills: w.kills ++ [log_size]}
  end

  defp phase(%Model{turn: nil}), do: nil
  defp phase(%Model{turn: %{phase: phase}}), do: phase

  defp send_request(%World{} = w, id, request) do
    req = :gen_statem.send_request(w.pid, request)
    %World{w | requests: Map.put(w.requests, req, id)}
  end

  # --- Checking

  defp check(%World{} = w, command) do
    # A new machine starts after a kill. The model already holds the resumed turn.
    w = if command == :kill_machine, do: start_machine(w), else: w
    expected = expectation(w.model)

    try do
      w = await_quiet(w, expected)
      w = await_settled(w)
      {state, _data} = Machine.get_state(w.pid)

      class = if state == :idle, do: :idle, else: :busy

      assert_equal(class, state_class(w.model), "state class")
      assert_equal(state, expected_state(w.model), "machine state")
      w
    rescue
      e ->
        reraise explain(e, w, command), __STACKTRACE__
    end
  end

  defp explain(%{message: message} = e, w, command) when is_binary(message) do
    %{
      e
      | message:
          "#{message}\n\nafter #{inspect(command)}\ncommands: #{inspect(w.trace)}\nmodel: #{inspect(w.model, limit: :infinity)}\nobserved: #{inspect(w.observed)}\nmachine: #{machine_summary(w)}"
    }
  end

  defp explain(e, _w, _command), do: e

  # What the machine and the tasks look like when a check fails, to tell a wrong model from a
  # defect.
  defp machine_summary(%World{} = w) do
    {state, data} = Machine.get_state(w.pid)

    tasks =
      for t <- SuperPi.Repo.all(from(t in SuperPi.Durable.Schemas.Task, order_by: t.id)),
          do: {t.id, t.status, t.phase}

    "#{state} retry_count=#{data.retry_count} active_task=#{inspect(data.active_task_id)} " <>
      "reply_from=#{inspect(data.reply_from)} tasks=#{inspect(tasks)}"
  catch
    kind, reason -> "unavailable (#{kind}: #{inspect(reason)})"
  end

  defp assert_equal(same, same, _what), do: :ok

  defp assert_equal(actual, expected, what),
    do:
      raise(ExUnit.AssertionError,
        message:
          "#{what}: the machine has #{inspect(actual)}, the model expects #{inspect(expected)}"
      )

  # Waits until the machine waits for what the model says it waits for.
  defp await_quiet(%World{} = w, expected) do
    Wait.eventually(
      fn ->
        {state, _} = Machine.get_state(w.pid)

        # A short backoff also shows `:sleeping_backoff`: the step count tells the two apart.
        Controller.served(w.ctrl) == w.model.consumed and
          quiet?(expected, state, w)
      end,
      interval: 1,
      message: "the machine to reach #{inspect(expected)}"
    )

    w
  end

  defp quiet?(expected, state, w) do
    case expected do
      :idle -> state == :idle
      :llm -> state == :streaming_llm and Controller.waiting?(w.ctrl)
      {:tool, key} -> state == :executing_tools and Controller.blocked_key(w.ctrl) == key
      :children -> state == :awaiting_children
      :sleeping -> state == :sleeping_backoff
    end
  end

  # Collects replies until the replies that arrived equal the model's settled submissions.
  defp await_settled(%World{} = w) do
    key = {__MODULE__, :world}
    Process.put(key, w)

    try do
      Wait.eventually(
        fn ->
          w = collect(Process.get(key))
          Process.put(key, w)
          w.observed == w.model.settled
        end,
        interval: 1,
        message: "the submissions to settle as the model expects"
      )

      Process.get(key)
    after
      Process.delete(key)
    end
  end

  defp collect(%World{requests: requests} = w) do
    Enum.reduce(requests, w, fn {req, id}, %World{} = acc ->
      case :gen_statem.wait_response(req, 0) do
        :timeout ->
          acc

        {:reply, reply} ->
          %World{
            acc
            | requests: Map.delete(acc.requests, req),
              observed: Map.put(acc.observed, id, classify(reply))
          }

        {:error, _reason} ->
          %World{
            acc
            | requests: Map.delete(acc.requests, req),
              observed: Map.put(acc.observed, id, :exit)
          }
      end
    end)
  end

  defp classify({:ok, :steered}), do: :steered
  defp classify({:ok, %{mode: :write}}), do: :write
  defp classify({:ok, %{summary: _}}), do: :compact
  defp classify({:ok, :noop}), do: :compact
  defp classify({:ok, :cancelled}), do: :compact
  defp classify({:ok, _message}), do: :ok_turn
  defp classify({:error, :cancelled}), do: :cancelled
  defp classify({:error, _reason}), do: :error

  # --- Draining and the end conditions

  defp drain(%World{} = w, steps \\ 0) do
    case drain_command(w.model) do
      nil ->
        w

      _ when steps > 200 ->
        raise ExUnit.AssertionError,
          message: "the model did not drain after 200 steps: #{inspect(w.model)}"

      command ->
        drain(execute(command, w), steps + 1)
    end
  end

  defp finish(%World{} = w) do
    {:idle, _} = Machine.get_state(w.pid)

    # Every accepted submission settled, in the model and in the machine.
    unsettled = Map.keys(w.model.accepted) -- Map.keys(w.observed)

    if unsettled != [],
      do:
        raise(ExUnit.AssertionError,
          message:
            "submissions that never settled: #{inspect(unsettled)}\ncommands: #{inspect(w.trace)}"
        )

    # Each ledger key was applied at most once.
    for n <- 1..max(w.model.next_key - 1, 1)//1, LedgerTool.count(w.ledger, "k#{n}") > 1 do
      raise ExUnit.AssertionError,
        message:
          "ledger key k#{n} applied #{LedgerTool.count(w.ledger, "k#{n}")} times\ncommands: #{inspect(w.trace)}"
    end

    # The transcript that the model would get is well formed.
    messages = Context.derive(w.conversation_id).messages
    problems = SuperPi.Testing.HarnessCase.transcript_problems(messages)

    if problems != [],
      do:
        raise(ExUnit.AssertionError,
          message: "malformed transcript: #{inspect(problems)}\ncommands: #{inspect(w.trace)}"
        )

    log = Events.log(w.events)

    grammar_violations(log, w.kills, w.known_defects)
    |> case do
      [] ->
        :ok

      violations ->
        raise ExUnit.AssertionError,
          message: "event grammar: #{inspect(violations)}\ncommands: #{inspect(w.trace)}"
    end

    Invariants.assert_invariants!()

    states = for %{"type" => "state_changed", "status" => s} <- log, into: MapSet.new(), do: s
    %{states: states, kills: length(w.kills), commands: length(w.trace)}
  end

  # A resumed turn starts again with the same turn id, which the grammar reads as a second start.
  # So the log is checked in pieces that end at each kill; only the last piece must be complete.
  defp grammar_violations(log, kills, known_defects) do
    bounds = Enum.zip([0 | kills], kills ++ [length(log)])
    cancelled = for %{"type" => "turn_cancelled", "turn_id" => id} <- log, do: id

    bounds
    |> Enum.with_index()
    |> Enum.flat_map(fn {{from, to}, i} ->
      complete? = i == length(bounds) - 1
      log |> Enum.slice(from, to - from) |> Events.check_grammar(complete: complete?)
    end)
    |> Enum.reject(fn
      {:tool_unfinished, turn, _call} ->
        :cancel_leaves_tool_open in known_defects and turn in cancelled

      _other ->
        false
    end)
  end
end
