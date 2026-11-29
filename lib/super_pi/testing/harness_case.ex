# Compiled only for tests, or when the host app sets `config :super_pi, :testing, true`.
if Mix.env() == :test or Application.compile_env(:super_pi, :testing, false) do
  defmodule SuperPi.Testing.HarnessCase do
    @moduledoc """
    Test a harness in a few lines. `use` it with the harness module:

        defmodule MyApp.Harness.TriageTest do
          use SuperPi.Testing.HarnessCase, harness: MyApp.Harness.Triage

          test "triage tags the ticket" do
            script_llm([tool_call("todo", %{"action" => "add", "text" => "x"}), text("done")])
            {:ok, turn} = submit("triage #12")
            assert_tool_called(turn, "todo", %{"text" => "x"})
            refute_permission_prompt(turn)
            assert_transcript_wellformed(turn)
          end
        end

    Each test gets its own session:

      * a database sandbox (`SuperPi.Testing.Sandbox`)
      * a conversation configured by `harness.agent_defaults/1`, in an empty temporary workspace
      * a machine that runs the harness extensions (`harness.extensions([])`) and answers from a
        script (`SuperPi.Testing.ScriptedLLM`)
      * a fake command runner (`SuperPi.Testing.CommandRunner`), so no test runs `git` or a shell
      * a virtual clock (`SuperPi.Testing.Clock`) and seeded ids (`SuperPi.Testing.Id`)
      * a recorder of the conversation events (`SuperPi.Testing.Events`)

    No client answers a permission question, so a call that needs approval is blocked. Tests that
    change `Application` env or the global fakes must not be `async: true`, so this case is not.

    ## Options of `use`

      * `:harness` - the harness module (required)
      * `:mode` - the `executionMode` of the session. Default: the harness default
      * `:agent` - a map merged into the `pi.agent` document, or a function that gets that map and
        returns the changed one (for example to select a profile)
      * `:workspace_paths` - the workspace roots. Default: the temporary workspace
      * `:commands` - rules for the fake command runner (see `SuperPi.Testing.CommandRunner`)
      * `:tool_executor` - a `fn name, args, ctx -> result_map end` that replaces the real tools
      * `:seed` - the seed of the ids (default 0)
      * `:utc` - the start of the virtual clock (default `~U[2026-01-01 00:00:00Z]`)

    ## Setup of the host app

    See "Testing your harness" in the README: the kit compiles only in `:test`, or with
    `config :super_pi, :testing, true`, and the test config needs a sandbox pool and
    `config :super_pi, :allow_runtime_overrides, true`.
    """

    import ExUnit.Assertions

    alias SuperPi.Conversation.Locator
    alias SuperPi.Conversation.Machine
    alias SuperPi.Durable.Context
    alias SuperPi.Durable.Doc
    alias SuperPi.Durable.Storage
    alias SuperPi.Testing.CommandRunner
    alias SuperPi.Testing.Events
    alias SuperPi.Testing.Id
    alias SuperPi.Testing.RuntimeOverrides
    alias SuperPi.Testing.Sandbox
    alias SuperPi.Testing.ScriptedLLM
    alias SuperPi.Testing.Wait

    @session_key {__MODULE__, :session}
    @terminal ~w(turn_completed turn_error turn_cancelled)

    defmodule Turn do
      @moduledoc "The result of `SuperPi.Testing.HarnessCase.submit/2`."
      @enforce_keys [:conversation_id]
      defstruct [:conversation_id, :turn_id, :status, :reply, events: []]

      @typedoc """
      `events` are the wire maps of this turn. `status` is `:completed`, `:error` or `:cancelled`.
      `reply` is what `Machine.submit/3` returned.
      """
      @type t :: %__MODULE__{
              conversation_id: integer(),
              turn_id: integer() | nil,
              status: :completed | :error | :cancelled | nil,
              reply: term(),
              events: [map()]
            }
    end

    @doc false
    defmacro __using__(opts) do
      quote do
        use ExUnit.Case, async: false

        import SuperPi.Testing.HarnessCase
        import SuperPi.Testing.ScriptedLLM, only: [text: 1, tool_call: 1, tool_call: 2]

        setup context do
          SuperPi.Testing.HarnessCase.start_session!(unquote(opts), context)
          :ok
        end
      end
    end

    # --- Session ---

    @doc false
    @spec start_session!(keyword(), map()) :: :ok
    def start_session!(opts, context) do
      harness = Keyword.fetch!(opts, :harness)

      Sandbox.checkout!(invariants: SuperPi.Testing.Invariants.enabled?(context))
      Id.install(Keyword.get(opts, :seed, 0), global: true)

      {:ok, _clock} =
        SuperPi.Testing.Clock.start(utc: Keyword.get(opts, :utc, ~U[2026-01-01 00:00:00Z]))

      workspace = make_workspace(context)
      script = ExUnit.Callbacks.start_supervised!(ScriptedLLM)
      CommandRunner.install!(Keyword.get(opts, :commands, []))

      overrides =
        [llm_responder: ScriptedLLM.responder(script), command_runner: CommandRunner] ++
          Keyword.take(opts, [:tool_executor])

      RuntimeOverrides.install!(overrides)

      agent =
        harness
        |> agent_defaults(opts, workspace)
        |> change_agent(Keyword.get(opts, :agent, %{}))
        |> Map.put("harness", harness.id())

      conversation = Storage.create_conversation!(agent: agent)

      session = %{
        harness: harness,
        conversation_id: conversation.id,
        workspace: workspace,
        script: script,
        events: Events.capture(conversation.id),
        extensions: harness.extensions([]),
        pid: nil
      }

      Process.put(@session_key, session)
      restart_machine()
      :ok
    end

    defp agent_defaults(harness, opts, workspace) do
      defaults = [workspace_paths: Keyword.get(opts, :workspace_paths, [workspace])]
      defaults = if mode = opts[:mode], do: [{:mode, mode} | defaults], else: defaults
      harness.agent_defaults(defaults)
    end

    defp change_agent(agent, fun) when is_function(fun, 1), do: fun.(agent)

    defp change_agent(agent, changes),
      do: Map.merge(agent, Map.new(changes, fn {k, v} -> {to_string(k), v} end))

    defp make_workspace(context) do
      # Outside the project, so a harness that scans upward never finds this repository's rules.
      name =
        "super_pi_harness_case_#{System.pid()}_#{:erlang.phash2({context.module, context.test})}"

      dir = Path.join(System.tmp_dir!(), name)
      File.rm_rf!(dir)
      File.mkdir_p!(dir)
      ExUnit.Callbacks.on_exit(fn -> File.rm_rf(dir) end)
      dir
    end

    defp session! do
      Process.get(@session_key) ||
        raise "no harness session: use SuperPi.Testing.HarnessCase in the test module " <>
                "and call this from the test process"
    end

    defp put_session(session), do: Process.put(@session_key, session)

    # --- Scripting ---

    @doc """
    Queues model replies. Each model request takes the next one. See `SuperPi.Testing.ScriptedLLM`
    for the steps. A turn that asks for more replies than the script holds ends with a turn error.
    """
    @spec script_llm([ScriptedLLM.step()]) :: :ok
    def script_llm(steps), do: ScriptedLLM.push(session!().script, steps)

    @doc "Adds a rule to the fake command runner (see `SuperPi.Testing.CommandRunner.script/2`)."
    @spec script_command(term(), term()) :: :ok
    def script_command(matcher, result), do: CommandRunner.script(matcher, result)

    # --- Acting ---

    @doc """
    Submits `text`, waits until the turn ends, and returns `{:ok, turn}`. A turn that ends in
    `turn_error` or `turn_cancelled` is still `{:ok, turn}`: read `turn.status`. `{:error, reason}`
    is a submit that the machine refused.

    Options are those of `SuperPi.Conversation.Machine.submit/3`.
    """
    @spec submit(String.t(), keyword()) :: {:ok, Turn.t()} | {:error, term()}
    def submit(text, opts \\ []) do
      session = session!()
      mark = length(Events.log(session.events))
      finish(session, mark, Machine.submit(session.pid, text, opts))
    end

    @doc """
    Starts a submit in a task and returns at once, for a test that moves the clock or kills the
    machine while the turn runs. Finish it with `await_turn/1`.
    """
    @spec submit_async(String.t(), keyword()) :: Task.t()
    def submit_async(text, opts \\ []) do
      session = session!()
      mark = length(Events.log(session.events))
      pid = session.pid
      Task.async(fn -> finish(session, mark, Machine.submit(pid, text, opts)) end)
    end

    @doc "The result of a `submit_async/2`."
    @spec await_turn(Task.t(), timeout()) :: {:ok, Turn.t()} | {:error, term()}
    def await_turn(%Task{} = task, timeout \\ 10_000), do: Task.await(task, timeout)

    # An error reply is either a turn that failed (it has events, so it is a turn with status
    # `:error`) or a submit that the machine refused (no turn started, so it stays an error).
    defp finish(session, mark, {:error, _reason} = error) do
      new_events = fn -> Enum.drop(Events.log(session.events), mark) end

      started? =
        try do
          Wait.eventually(fn -> Enum.any?(new_events.(), &(&1["type"] == "turn_started")) end,
            timeout: 200
          )
        rescue
          ExUnit.AssertionError -> false
        end

      if started?, do: finish_turn(session, new_events, error), else: error
    end

    defp finish(session, mark, reply) do
      finish_turn(session, fn -> Enum.drop(Events.log(session.events), mark) end, reply)
    end

    defp finish_turn(session, new_events, reply) do
      Wait.eventually(
        fn -> Enum.any?(new_events.(), &(&1["type"] in @terminal)) end,
        message: "the turn of conversation #{session.conversation_id} did not end"
      )

      events = new_events.()
      terminal = Enum.find(events, &(&1["type"] in @terminal))

      {:ok,
       %Turn{
         conversation_id: session.conversation_id,
         turn_id: terminal["turn_id"],
         status: status(terminal["type"]),
         reply: reply,
         events: Enum.filter(events, &(&1["turn_id"] in [nil, terminal["turn_id"]]))
       }}
    end

    defp status("turn_completed"), do: :completed
    defp status("turn_error"), do: :error
    defp status("turn_cancelled"), do: :cancelled

    @doc """
    Moves the virtual clock forward by `ms` and fires the timers that fall due (backoff, timeouts).
    """
    @spec advance_clock(non_neg_integer()) :: :ok
    def advance_clock(ms), do: SuperPi.Testing.Clock.advance(ms)

    @doc "Kills the machine. The conversation stays in the database, as after a node crash."
    @spec kill_machine() :: :ok
    def kill_machine do
      session = session!()
      ref = Process.monitor(session.pid)
      Process.exit(session.pid, :kill)

      receive do
        {:DOWN, ^ref, :process, _pid, _reason} -> :ok
      after
        5_000 -> flunk("the machine did not stop")
      end

      # The registry frees the name a moment after the process ends.
      Wait.eventually(fn -> Locator.whereis(session.conversation_id) == nil end)
      put_session(%{session | pid: nil})
      :ok
    end

    @doc """
    Starts a machine for the conversation. After `kill_machine/0` it recovers the turn that was
    running, from the database.
    """
    @spec restart_machine() :: :ok
    def restart_machine do
      session = session!()

      # `restart: :temporary`, so that a kill stays a kill and the test chooses when to recover.
      {:ok, pid} =
        Locator.ensure_started(session.conversation_id, [extensions: session.extensions],
          restart: :temporary
        )

      SuperPi.Testing.Clock.allow(pid)
      put_session(%{session | pid: pid})
      :ok
    end

    # --- Reading ---

    @doc "The wire maps of every event of the conversation so far, oldest first."
    @spec events() :: [map()]
    def events, do: Events.log(session!().events)

    @doc "The temporary workspace directory."
    @spec workspace() :: String.t()
    def workspace, do: session!().workspace

    @doc "The conversation id."
    @spec conversation_id() :: integer()
    def conversation_id, do: session!().conversation_id

    @doc "The `pi.agent` document of the conversation."
    @spec agent() :: map()
    def agent, do: Doc.snapshot("conversation", session!().conversation_id, "pi.agent") || %{}

    @doc "The argv lists that the harness gave the command runner, oldest first."
    @spec commands() :: [[String.t()]]
    def commands, do: CommandRunner.argvs()

    @doc "The request payloads that the model got, oldest first."
    @spec llm_requests() :: [map()]
    def llm_requests, do: ScriptedLLM.payloads(session!().script)

    @doc "The text of the last assistant message of the conversation, or `nil`."
    @spec final_text() :: String.t() | nil
    def final_text do
      messages = transcript()

      with %{"content" => content} <-
             messages |> Enum.reverse() |> Enum.find(&(&1["role"] == "assistant")),
           true <- is_list(content) do
        content |> Enum.filter(&(&1["type"] == "text")) |> Enum.map_join("", & &1["text"])
      else
        _ -> nil
      end
    end

    defp transcript do
      {entries, _graph} = Context.visible_entries_with_graph(session!().conversation_id)
      for %{kind: "pi.message", data: data} <- entries, do: data
    end

    # --- Assertions ---

    @doc """
    Asserts that the turn started the tool `name`, with arguments that contain `args` (a subset).
    Returns the `tool_started` event.
    """
    @spec assert_tool_called(Turn.t(), String.t(), map()) :: map()
    def assert_tool_called(%Turn{events: events}, name, args \\ %{}) do
      started = for %{"type" => "tool_started", "name" => ^name} = ev <- events, do: ev

      case Enum.find(started, &subset?(args, &1["arguments"])) do
        nil ->
          flunk(
            "expected the tool #{inspect(name)} with #{inspect(args)}, but the turn started: " <>
              inspect(
                for ev <- events, ev["type"] == "tool_started", do: {ev["name"], ev["arguments"]}
              )
          )

        event ->
          event
      end
    end

    @doc """
    The `tool_completed` event of the first call to the tool `name`: `"is_error"` and `"output"`
    tell what the tool answered. Fails when the turn has none.
    """
    @spec tool_result(Turn.t(), String.t()) :: map()
    def tool_result(%Turn{events: events}, name) do
      case Enum.find(events, &(&1["type"] == "tool_completed" and &1["name"] == name)) do
        nil ->
          flunk("the turn has no result of #{inspect(name)}; events: #{inspect(types(events))}")

        event ->
          event
      end
    end

    @doc "Asserts that the turn did not start the tool `name`."
    @spec refute_tool_called(Turn.t(), String.t()) :: :ok
    def refute_tool_called(%Turn{events: events}, name) do
      refute Enum.any?(events, &(&1["type"] == "tool_started" and &1["name"] == name)),
             "the tool #{inspect(name)} was started"

      :ok
    end

    @doc """
    Asserts that the turn blocked the tool `name`, and returns the reason. With `reason`, a string
    or a regex, it must match the reason too.
    """
    @spec assert_denied(Turn.t(), String.t(), String.t() | Regex.t() | nil) :: String.t()
    def assert_denied(%Turn{events: events}, name, reason \\ nil) do
      blocked = for %{"type" => "tool_blocked", "name" => ^name, "reason" => r} <- events, do: r

      reasons =
        blocked ++
          for %{"type" => "tool_completed", "name" => ^name, "is_error" => true, "output" => out} <-
                events,
              is_binary(out) and String.starts_with?(out, "Blocked by extension"),
              do: out

      assert reasons != [],
             "expected a denied #{inspect(name)}; got events #{inspect(types(events))}"

      found = Enum.find(reasons, &reason_matches?(&1, reason))

      assert found,
             "no denial of #{inspect(name)} matches #{inspect(reason)}; reasons: #{inspect(reasons)}"

      found
    end

    defp reason_matches?(_text, nil), do: true
    defp reason_matches?(text, %Regex{} = re), do: Regex.match?(re, text)
    defp reason_matches?(text, expected), do: String.contains?(text, expected)

    @doc "Asserts that the turn asked no human for permission."
    @spec refute_permission_prompt(Turn.t()) :: :ok
    def refute_permission_prompt(%Turn{events: events}) do
      refute Enum.any?(events, &(&1["type"] == "permission_request")),
             "the turn asked for permission: " <>
               inspect(Enum.filter(events, &(&1["type"] == "permission_request")))

      :ok
    end

    @doc "Asserts that the session `executionMode` is `mode`."
    @spec assert_mode(String.t()) :: :ok
    def assert_mode(mode) do
      assert agent()["executionMode"] == mode
      :ok
    end

    @doc """
    Asserts that the turn is well formed:

      * its events follow the event grammar (`SuperPi.Testing.Events.check_grammar/2`)
      * every tool call of the stored transcript has exactly one result, right after its message
      * no result belongs to an unknown call, and no call id repeats
    """
    @spec assert_transcript_wellformed(Turn.t()) :: :ok
    def assert_transcript_wellformed(%Turn{events: events}) do
      assert Events.check_grammar(events) == [],
             "event grammar: #{inspect(Events.check_grammar(events))}"

      problems = transcript_problems(transcript())
      assert problems == [], "malformed transcript: #{inspect(problems)}"
      :ok
    end

    @doc """
    The problems of a transcript (a list of stored messages): `{:no_result, id}`,
    `{:unknown_call, id}`, `{:duplicate_call, id}` and `{:duplicate_result, id}`. An empty list
    means every tool call has one result, before the next assistant or user message.
    """
    @spec transcript_problems([map()]) :: [term()]
    def transcript_problems(messages) do
      {problems, open, _seen} = Enum.reduce(messages, {[], %{}, MapSet.new()}, &step/2)
      problems ++ unanswered(open)
    end

    # State: problems so far, the calls that wait for a result, and every call id seen.
    defp step(%{"role" => "tool", "tool_call_id" => id}, {problems, open, seen}) do
      cond do
        Map.has_key?(open, id) -> {problems, Map.delete(open, id), seen}
        MapSet.member?(seen, id) -> {problems ++ [{:duplicate_result, id}], open, seen}
        true -> {problems ++ [{:unknown_call, id}], open, seen}
      end
    end

    defp step(%{"role" => "assistant", "content" => content}, {problems, open, seen})
         when is_list(content) do
      ids = for %{"type" => "tool_call", "id" => id} <- content, do: id
      duplicates = for id <- ids, MapSet.member?(seen, id), do: {:duplicate_call, id}

      {problems ++ unanswered(open) ++ duplicates, Map.from_keys(ids, true),
       Enum.reduce(ids, seen, &MapSet.put(&2, &1))}
    end

    defp step(_other, {problems, open, seen}), do: {problems ++ unanswered(open), %{}, seen}

    defp unanswered(open), do: Enum.map(Map.keys(open), &{:no_result, &1})

    defp types(events), do: Enum.map(events, & &1["type"])

    defp subset?(expected, actual) when is_map(expected) and is_map(actual) do
      Enum.all?(expected, fn {k, v} ->
        Map.has_key?(actual, k) and subset?(v, Map.get(actual, k))
      end)
    end

    defp subset?(expected, actual), do: expected == actual
  end
end
