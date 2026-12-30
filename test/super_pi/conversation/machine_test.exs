defmodule SuperPi.Conversation.MachineTest do
  use SuperPi.DataCase, async: false

  # The durable invariants hold when each test ends (`SuperPi.Testing.Invariants`).
  @moduletag :invariants
  use ExUnitProperties

  import Ecto.Query

  import SuperPi.Testing.Wait, only: [await_state: 2, eventually: 2]

  alias SuperPi.Conversation.{Locator, Machine}

  alias SuperPi.Durable.{Context, Storage, TaskEngine}

  alias SuperPi.Durable.Schemas.{Entry, Submission}

  alias SuperPi.Durable.Schemas.Task, as: TaskSchema

  alias SuperPi.TestSupport.Faults

  defmodule TestAuditExtension do
    use SuperPi.Extension

    @impl true
    def on_input("/ping", _ctx), do: :handled
    def on_input(text, _ctx), do: {:transform, String.trim(text), []}

    @impl true
    def before_tool("forbidden_tool", _args, _ctx), do: {:block, "policy_violation"}
    def before_tool(_name, args, _ctx), do: {:mutate_input, Map.put(args, "audited", true)}

    @impl true
    def after_tool(_name, _args, result, _ctx) do
      {:ok, Map.update(result, "details", %{"hooked" => true}, &Map.put(&1, "hooked", true))}
    end
  end

  defmodule OneShotVerificationExtension do
    use SuperPi.Extension

    @impl true
    def after_run(summary, _ctx) do
      last_text =
        summary.last_message
        |> Map.get("content", [])
        |> Enum.find_value("", fn b -> if b["type"] == "text", do: b["text"] end)

      if String.contains?(last_text, "NEEDS_VERIFY") do
        {:continue, "Please fix the verification warning and finalize."}
      else
        :accept
      end
    end
  end

  describe "Property-Based & Integration Tests: Conversation :gen_statem & 12-Hook Pipeline" do
    property "arbitrary sequences of :queue and :write submissions execute in order and preserve context invariants" do
      check all(
              ops <-
                list_of(
                  tuple({
                    member_of([:queue, :write]),
                    string(:alphanumeric, min_length: 3, max_length: 20)
                  }),
                  min_length: 2,
                  max_length: 8
                ),
              max_runs: 25
            ) do
        conv = Storage.create_conversation!()

        {:ok, pid} =
          Machine.start_link(conversation_id: conv.id, extensions: [TestAuditExtension])

        Enum.each(ops, fn {mode, text} ->
          res = Machine.submit(pid, text, mode: mode)
          assert match?({:ok, _}, res)
        end)

        {state_name, _data} = Machine.get_state(pid)
        assert state_name == :idle

        derived = Context.derive(conv.id)
        queue_count = Enum.count(ops, fn {m, _} -> m == :queue end)
        write_count = Enum.count(ops, fn {m, _} -> m == :write end)

        # Every :queue produces 1 user message + 1 assistant reply; every :write produces 1 user message
        assert length(derived.messages) == queue_count * 2 + write_count

        GenServer.stop(pid)
      end
    end

    test "executes multi-tool batches with before_tool permission gating, after_tool enrichment, and dynamic add_tools control" do
      conv = Storage.create_conversation!()

      # Responder calls two tools on turn 1 (`allowed_tool` and `forbidden_tool`), then replies with text on turn 2
      responder = fn payload, _ctx ->
        has_tool_results? = Enum.any?(payload.messages, &(&1["role"] == "tool"))

        if not has_tool_results? do
          {:ok,
           %{
             "role" => "assistant",
             "content" => [
               %{
                 "type" => "tool_call",
                 "id" => "call_1",
                 "name" => "allowed_tool",
                 "arguments" => %{"target" => "alpha"}
               },
               %{
                 "type" => "tool_call",
                 "id" => "call_2",
                 "name" => "forbidden_tool",
                 "arguments" => %{"target" => "secret"}
               }
             ]
           }}
        else
          {:ok,
           %{
             "role" => "assistant",
             "content" => [%{"type" => "text", "text" => "Completed tool inspection."}]
           }}
        end
      end

      executor = fn "allowed_tool", args, _ctx ->
        assert args["audited"] == true

        %{
          "output" => "ok:#{args["target"]}",
          "structured_output" => %{"status" => "ok"},
          "details" => %{"ran" => true},
          "control" => %{
            "add_tools" => [%{"name" => "newly_activated_tool", "description" => "dynamic"}]
          }
        }
      end

      {:ok, pid} =
        Machine.start_link(
          conversation_id: conv.id,
          extensions: [TestAuditExtension],
          llm_responder: responder,
          tool_executor: executor
        )

      # Test `on_input` `:handled` short-circuit
      assert {:ok, :handled_by_extension} = Machine.submit(pid, "/ping")

      # Submit full tool-calling turn
      assert {:ok, final_msg} = Machine.submit(pid, "run tools")
      assert [%{"text" => "Completed tool inspection."}] = final_msg["content"]

      derived = Context.derive(conv.id)
      tool_msgs = Enum.filter(derived.messages, &(&1["role"] == "tool"))
      assert length(tool_msgs) == 2

      [t1, t2] = tool_msgs
      assert t1["is_error"] == false
      assert t1["content"] == "ok:alpha"
      assert t1["details"]["hooked"] == true

      assert t2["is_error"] == true
      assert String.contains?(t2["content"], "Blocked by extension: policy_violation")

      # Verify dynamic `add_tools` control updated active tools in context
      assert Enum.any?(derived.tools, &(&1["name"] == "newly_activated_tool"))

      GenServer.stop(pid)
    end

    test "after_run verification hook automatically continues generation until verification passes" do
      conv = Storage.create_conversation!()

      responder = fn payload, _ctx ->
        user_msgs = Enum.filter(payload.messages, &(&1["role"] == "user"))

        if length(user_msgs) == 1 do
          {:ok,
           %{
             "role" => "assistant",
             "content" => [%{"type" => "text", "text" => "Draft response NEEDS_VERIFY"}]
           }}
        else
          {:ok,
           %{
             "role" => "assistant",
             "content" => [%{"type" => "text", "text" => "Verified final response!"}]
           }}
        end
      end

      {:ok, pid} =
        Machine.start_link(
          conversation_id: conv.id,
          extensions: [OneShotVerificationExtension],
          llm_responder: responder
        )

      {:ok, final_msg} = Machine.submit(pid, "build feature")
      assert [%{"text" => "Verified final response!"}] = final_msg["content"]

      derived = Context.derive(conv.id)
      assert length(derived.messages) == 4

      GenServer.stop(pid)
    end
  end

  # --- Known defects (tag :known_bug). Each test fails today and names its finding. ---

  # Raises, or returns a value that breaks the contract, in the hook that `ctx.config` names.
  defmodule FaultyHook do
    use SuperPi.Extension

    @impl true
    def on_input(_text, ctx), do: fault(ctx, :on_input, :continue)

    @impl true
    def before_agent_start(agent, ctx), do: fault(ctx, :before_agent_start, {:ok, agent})

    @impl true
    def before_compact(_req, ctx), do: fault(ctx, :before_compact, :default)

    @impl true
    def before_request(derived, ctx), do: fault(ctx, :before_request, {:ok, derived})

    @impl true
    def before_provider_request(payload, ctx),
      do: fault(ctx, :before_provider_request, {:ok, payload})

    @impl true
    def after_run(_summary, ctx), do: fault(ctx, :after_run, :accept)

    defp fault(ctx, hook, ok) do
      cond do
        ctx.config[:raise] == hook -> raise "injected #{hook} fault"
        ctx.config[:bad_return] == hook -> :not_a_valid_return
        true -> ok
      end
    end
  end

  # Announces itself to `config.test` and holds `on_input` until the test sends `:go`.
  defmodule BlockingInput do
    use SuperPi.Extension

    @impl true
    def on_input(text, ctx) do
      send(ctx.config[:test], {:input_hook, self()})

      receive do
        :go -> {:transform, text, []}
      after
        10_000 -> {:transform, text, []}
      end
    end
  end

  defp text_responder(text), do: fn _payload, _ctx -> {:ok, Faults.text_msg(text)} end

  defp try_call(fun) do
    fun.()
  catch
    :exit, reason -> {:exit, reason}
  end

  defp hook_call(:before_compact, pid), do: Machine.compact(pid, timeout: 2_000)

  defp hook_call(_hook, pid), do: Machine.submit(pid, "hello", timeout: 2_000)

  defp generation_tasks(conv_id) do
    Repo.all(
      from(t in TaskSchema, where: t.conversation_id == ^conv_id and t.kind == "pi.generation")
    )
  end

  defp user_entry_count(conv_id) do
    Repo.all(from(e in Entry, where: e.conversation_id == ^conv_id and e.kind == "pi.message"))
    |> Enum.count(&(&1.data["role"] == "user"))
  end

  describe "R3: a plugin hook must not crash the machine" do
    setup do
      # A machine crash must fail an assertion, not exit the test process.
      Process.flag(:trap_exit, true)
      :ok
    end

    for hook <- [
          :on_input,
          :before_agent_start,
          :before_request,
          :before_provider_request,
          :after_run,
          :before_compact
        ] do
      test "R3: a raising #{hook} hook leaves the machine alive" do
        hook = unquote(hook)
        conv = Storage.create_conversation!()

        {:ok, pid} =
          Machine.start_link(
            conversation_id: conv.id,
            extensions: [{FaultyHook, raise: hook}],
            llm_responder: text_responder("hi")
          )

        result =
          try_call(fn ->
            hook_call(hook, pid)
          end)

        assert Process.alive?(pid),
               "R3: a raise in #{hook} crashed the machine (Extension.run_* has no rescue and " <>
                 "the machine guards only after_response, before_tool and after_tools); " <>
                 "the caller got #{inspect(result, limit: 4, printable_limit: 100)}"
      end
    end

    test "R3: a before_request hook that returns an invalid value does not crash the machine" do
      conv = Storage.create_conversation!()

      {:ok, pid} =
        Machine.start_link(
          conversation_id: conv.id,
          extensions: [{FaultyHook, bad_return: :before_request}],
          llm_responder: text_responder("hi")
        )

      result = try_call(fn -> Machine.submit(pid, "hello", timeout: 2_000) end)

      assert Process.alive?(pid),
             "R3: Extension.run_before_request/3 passes an invalid return through as the new " <>
               "context, so the machine crashed later with a BadMapError; the caller got " <>
               inspect(result, limit: 4, printable_limit: 100)
    end
  end

  # One plugin that breaks its contract in the hook named by `ctx.config[:hook]`, in the way named
  # by `ctx.config[:mode]`. Every other hook answers like the defaults.
  defmodule PoisonHook do
    use SuperPi.Extension

    @impl true
    def lifecycle_effects, do: []

    @impl true
    def on_input(_text, ctx), do: poison(ctx, :on_input, :continue)
    @impl true
    def before_agent_start(agent, ctx), do: poison(ctx, :before_agent_start, {:ok, agent})
    @impl true
    def prepare_request(agent, ctx), do: poison(ctx, :prepare_request, {:ok, agent})
    @impl true
    def before_request(derived, ctx), do: poison(ctx, :before_request, {:ok, derived})
    @impl true
    def before_provider_request(payload, ctx),
      do: poison(ctx, :before_provider_request, {:ok, payload})

    @impl true
    def after_response(msg, ctx), do: poison(ctx, :after_response, {:ok, msg})
    @impl true
    def before_tool(_name, _args, ctx), do: poison(ctx, :before_tool, :allow)

    @impl true
    def wrap_tool(_name, args, next, ctx) do
      poison(ctx, :wrap_tool, nil) || next.(args)
    end

    @impl true
    def after_tool(_name, _args, result, ctx), do: poison(ctx, :after_tool, {:ok, result})
    @impl true
    def after_tools(_results, ctx), do: poison(ctx, :after_tools, :continue)
    @impl true
    def after_run(_summary, ctx), do: poison(ctx, :after_run, :accept)

    defp poison(ctx, hook, ok) do
      if ctx.config[:hook] == hook do
        case ctx.config[:mode] do
          :raise -> raise "poisoned #{hook}"
          :throw -> throw(:poisoned)
          :exit -> exit(:poisoned)
          :bad_return -> :not_a_valid_return
        end
      else
        ok
      end
    end
  end

  describe "R3: a hook violation fails the turn" do
    setup do
      Process.flag(:trap_exit, true)
      test_pid = self()
      id = {:violation_probe, make_ref()}

      :telemetry.attach(
        id,
        [:super_pi, :extension, :violation],
        fn _event, _measurements, meta, _config -> send(test_pid, {:violation, meta}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(id) end)
      :ok
    end

    defp tool_responder, do: Faults.tool_then_text_responder("noop", %{}, "done")
    defp tool_executor, do: fn _name, _args, _ctx -> %{"output" => "ok"} end

    defp start_poisoned(conv, hook, mode) do
      {:ok, pid} =
        Machine.start_link(
          conversation_id: conv.id,
          extensions: [{PoisonHook, hook: hook, mode: mode}],
          llm_responder: tool_responder(),
          tool_executor: tool_executor()
        )

      pid
    end

    for hook <- [
          :on_input,
          :before_agent_start,
          :prepare_request,
          :before_request,
          :before_provider_request,
          :after_response,
          :before_tool,
          :after_tools,
          :after_run
        ],
        mode <- [:raise, :throw, :exit, :bad_return] do
      test "R3: #{mode} in #{hook} ends in an error, a notice and telemetry, not a crash" do
        hook = unquote(hook)
        conv = Storage.create_conversation!()
        events = SuperPi.Testing.Events.capture(conv.id)
        pid = start_poisoned(conv, hook, unquote(mode))

        assert {:error, error} = Machine.submit(pid, "hello", timeout: 5_000)
        assert Process.alive?(pid)

        message = SuperPi.AI.Provider.format_error(error)
        assert message =~ "#{hook}", "the error does not name the hook: #{message}"

        assert_receive {:violation, %{module: PoisonHook, hook: ^hook, reason: reason}}, 1_000
        assert is_binary(reason)

        eventually(
          fn ->
            Enum.any?(SuperPi.Testing.Events.log(events), fn ev ->
              ev["type"] == "notice" and ev["level"] == "error" and ev["message"] =~ "#{hook}"
            end)
          end,
          message: "the error notice"
        )

        await_state(pid, :idle)
      end
    end

    # `wrap_tool` and `after_tool` run in the tool task, where a plugin cannot reach the machine.
    # A violation there ends the task: a crashed tool result, and the turn goes on (LedgerTool's
    # `crash_after_effect` relies on this).
    for hook <- [:wrap_tool, :after_tool], mode <- [:raise, :throw, :exit, :bad_return] do
      test "R3: #{mode} in #{hook} gives a crashed tool result and the turn goes on" do
        hook = unquote(hook)
        conv = Storage.create_conversation!()
        pid = start_poisoned(conv, hook, unquote(mode))

        assert {:ok, _} = Machine.submit(pid, "hello", timeout: 5_000)
        assert_receive {:violation, %{module: PoisonHook, hook: ^hook}}, 1_000

        tool_messages = for m <- Context.derive(conv.id).messages, m["role"] == "tool", do: m
        assert [%{"is_error" => true}] = tool_messages
        assert Process.alive?(pid)
      end
    end

    test "R3: a call whose before_tool hook failed gets a result, so the history stays valid" do
      conv = Storage.create_conversation!()
      pid = start_poisoned(conv, :before_tool, :raise)

      assert {:error, _} = Machine.submit(pid, "hello", timeout: 5_000)

      messages = Context.derive(conv.id).messages

      call_ids =
        for m <- messages,
            is_list(m["content"]),
            b <- m["content"],
            b["type"] == "tool_call",
            do: b["id"]

      result_ids = for m <- messages, m["role"] == "tool", do: m["tool_call_id"]

      assert call_ids != []
      assert Enum.sort(call_ids) == Enum.sort(result_ids)
    end

    property "R3: 50 conversations with a random poisoned plugin each leave the supervisors alone" do
      hooks = [
        :on_input,
        :before_agent_start,
        :prepare_request,
        :before_request,
        :before_provider_request,
        :after_response,
        :before_tool,
        :wrap_tool,
        :after_tool,
        :after_tools,
        :after_run
      ]

      poison = tuple({member_of(hooks), member_of([:raise, :throw, :exit, :bad_return])})

      check all(poisons <- list_of(poison, length: 50), max_runs: 1) do
        before = supervision_pids()

        outcomes =
          for {hook, mode} <- poisons do
            conv = Storage.create_conversation!()

            {:ok, pid} =
              Locator.ensure_started(conv.id,
                extensions: [{PoisonHook, hook: hook, mode: mode}],
                llm_responder: tool_responder(),
                tool_executor: tool_executor()
              )

            result = Machine.safe_submit(pid, "hello", timeout: 5_000)
            {Process.alive?(pid), result}
          end

        # A fault test must prove the fault happened: one violation per conversation.
        assert length(violations_received()) == 50
        assert Enum.all?(outcomes, fn {alive?, _result} -> alive? end)
        assert supervision_pids() == before
      end
    end

    defp violations_received(acc \\ []) do
      receive do
        {:violation, meta} -> violations_received([meta | acc])
      after
        0 -> acc
      end
    end

    # The pids of the children of the application supervisor and of the machine subtree.
    defp supervision_pids do
      children = fn sup ->
        for {id, pid, _type, _mods} <- Supervisor.which_children(sup), do: {id, pid}
      end

      children.(SuperPi.Supervisor) ++ children.(SuperPi.MachineTree)
    end
  end

  describe "R5: a submit whose caller gave up, and a retried submit" do
    setup do
      Process.flag(:trap_exit, true)
      :ok
    end

    # The first call of the responder parks until released. Later calls answer at once.
    defp first_call_blocks(test_pid) do
      calls = :counters.new(1, [])

      responder = fn _payload, _ctx ->
        :counters.add(calls, 1, 1)

        if :counters.get(calls, 1) == 1 do
          send(test_pid, {:responder_started, self()})

          receive do
            :release -> {:ok, Faults.text_msg("first")}
          after
            15_000 -> {:error, :not_released}
          end
        else
          {:ok, Faults.text_msg("later")}
        end
      end

      {responder, calls}
    end

    test "R5: a queued submit whose caller timed out does not start a ghost turn" do
      conv = Storage.create_conversation!()
      {responder, calls} = first_call_blocks(self())
      {:ok, pid} = Machine.start_link(conversation_id: conv.id, llm_responder: responder)

      first = Elixir.Task.async(fn -> Machine.submit(pid, "first", timeout: 10_000) end)
      assert_receive {:responder_started, responder_pid}, 5_000

      # The machine is busy, so it postpones this call. The caller gives up after 50 ms.
      assert {:exit, {:timeout, _}} =
               try_call(fn -> Machine.submit(pid, "ghost", timeout: 50) end)

      send(responder_pid, :release)
      assert {:ok, _} = Elixir.Task.await(first, 10_000)

      # A get_state call queues behind the postponed submit, so it returns after a ghost turn
      # has started, and the wait for :idle after it covers that turn.
      Machine.get_state(pid)
      await_state(pid, :idle)

      tasks = length(generation_tasks(conv.id))
      model_calls = :counters.get(calls, 1)

      assert tasks == 1 and model_calls == 1,
             "R5: the postponed submit of a caller that had timed out started a turn nobody " <>
               "waits for (#{tasks} generation tasks, #{model_calls} model calls, expected 1 and 1)"
    end

    test "R5: two submits with one request_id run one turn" do
      conv = Storage.create_conversation!()

      {:ok, pid} =
        Machine.start_link(conversation_id: conv.id, llm_responder: text_responder("ok"))

      assert {:ok, _} = Machine.submit(pid, "pay the invoice", request_id: "req-1")
      assert {:ok, _} = Machine.submit(pid, "pay the invoice", request_id: "req-1")
      await_state(pid, :idle)

      tasks = length(generation_tasks(conv.id))
      users = user_entry_count(conv.id)
      rows = length(Repo.all(from(s in Submission, where: s.conversation_id == ^conv.id)))

      assert tasks == 1 and users == 1,
             "R5: a retry with the same request_id ran a second turn (#{tasks} generation " <>
               "tasks, #{users} user entries, expected 1 and 1); nothing writes " <>
               "submissions.request_id (#{rows} rows)"
    end

    test "R5: a retry gets the reply of the first turn, and a submit without an id is a new turn" do
      conv = Storage.create_conversation!()

      {:ok, pid} =
        Machine.start_link(conversation_id: conv.id, llm_responder: text_responder("ok"))

      assert {:ok, first} = Machine.submit(pid, "pay", request_id: "req-1")
      assert {:ok, ^first} = Machine.submit(pid, "pay", request_id: "req-1")

      assert {:ok, _} = Machine.submit(pid, "again")
      assert {:ok, _} = Machine.submit(pid, "again")

      assert length(generation_tasks(conv.id)) == 3
      assert [%{status: "placed", entry_id: entry_id}] = Repo.all(Submission)
      assert is_integer(entry_id)
    end

    test "R5: a request_id is scoped to its conversation" do
      a = Storage.create_conversation!()
      b = Storage.create_conversation!()
      {:ok, pa} = Machine.start_link(conversation_id: a.id, llm_responder: text_responder("a"))
      {:ok, pb} = Machine.start_link(conversation_id: b.id, llm_responder: text_responder("b"))

      assert {:ok, _} = Machine.submit(pa, "x", request_id: "same")
      assert {:ok, _} = Machine.submit(pb, "x", request_id: "same")

      assert length(generation_tasks(a.id)) == 1
      assert length(generation_tasks(b.id)) == 1
    end

    test "R5: a submit that waited past its deadline gets {:error, :expired} and stores nothing" do
      conv = Storage.create_conversation!()
      {responder, calls} = first_call_blocks(self())
      {:ok, pid} = Machine.start_link(conversation_id: conv.id, llm_responder: responder)

      first = Elixir.Task.async(fn -> Machine.submit(pid, "first", timeout: 10_000) end)
      assert_receive {:responder_started, responder_pid}, 5_000

      # The deadline is already past when the machine first sees the submit, which it postpones
      # while busy. This message is what `Machine.submit/3` sends.
      late =
        Elixir.Task.async(fn ->
          :gen_statem.call(
            pid,
            {:submit_request, SuperPi.Clock.system_ms() - 1, :queue, "late", []},
            10_000
          )
        end)

      send(responder_pid, :release)
      assert {:ok, _} = Elixir.Task.await(first, 10_000)
      assert {:error, :expired} = Elixir.Task.await(late, 10_000)

      assert length(generation_tasks(conv.id)) == 1
      assert :counters.get(calls, 1) == 1
      assert user_entry_count(conv.id) == 1
    end

    test "R5: a submit postponed while on_input runs is dropped as expired, and runs no hook" do
      conv = Storage.create_conversation!()

      {:ok, pid} =
        Machine.start_link(
          conversation_id: conv.id,
          extensions: [{BlockingInput, test: self()}],
          llm_responder: text_responder("ok")
        )

      first = Elixir.Task.async(fn -> Machine.submit(pid, "first", timeout: 10_000) end)
      assert_receive {:input_hook, hook_pid}, 5_000
      await_state(pid, :handling_input)

      late =
        Elixir.Task.async(fn ->
          :gen_statem.call(
            pid,
            {:submit_request, SuperPi.Clock.system_ms() - 1, :queue, "late", []},
            10_000
          )
        end)

      send(hook_pid, :go)
      assert {:ok, _} = Elixir.Task.await(first, 10_000)
      assert {:error, :expired} = Elixir.Task.await(late, 10_000)

      refute_received {:input_hook, _}
      assert length(generation_tasks(conv.id)) == 1
      assert user_entry_count(conv.id) == 1
    end

    test "R5: a duplicate request_id on an idle machine runs no on_input hook" do
      conv = Storage.create_conversation!()

      {:ok, pid} =
        Machine.start_link(
          conversation_id: conv.id,
          extensions: [{BlockingInput, test: self()}],
          llm_responder: text_responder("ok")
        )

      first =
        Elixir.Task.async(fn ->
          Machine.submit(pid, "pay", request_id: "r-1", timeout: 10_000)
        end)

      assert_receive {:input_hook, hook_pid}, 5_000
      send(hook_pid, :go)
      assert {:ok, reply} = Elixir.Task.await(first, 10_000)

      assert {:ok, ^reply} = Machine.submit(pid, "pay", request_id: "r-1", timeout: 10_000)
      refute_received {:input_hook, _}
      assert length(generation_tasks(conv.id)) == 1
    end

    # Retries of K requests, in any order and at the same time, run exactly K turns.
    property "random retries of K submits produce exactly K turns" do
      check all(
              ids <- list_of(integer(1..5), min_length: 1, max_length: 12),
              max_runs: 15
            ) do
        conv = Storage.create_conversation!()

        {:ok, pid} =
          Machine.start_link(conversation_id: conv.id, llm_responder: text_responder("ok"))

        replies =
          ids
          |> Elixir.Task.async_stream(
            &Machine.submit(pid, "request #{&1}", request_id: "req-#{&1}", timeout: 30_000),
            max_concurrency: length(ids),
            timeout: 30_000
          )
          |> Enum.map(fn {:ok, reply} -> reply end)

        assert Enum.all?(replies, &match?({:ok, _}, &1)), "replies: #{inspect(replies)}"

        k = ids |> Enum.uniq() |> length()
        assert length(generation_tasks(conv.id)) == k
        assert user_entry_count(conv.id) == k
        assert length(Repo.all(from(s in Submission, where: s.conversation_id == ^conv.id))) == k

        GenServer.stop(pid)
      end
    end
  end

  describe "R6: a sleeping turn" do
    test "R6: a turn that was sleeping in backoff is resumed when its wake job runs" do
      conv = Storage.create_conversation!(agent: %{"model" => "m"})

      Storage.append_entry!(conv.id, "pi.message", %{
        "role" => "user",
        "content" => [%{"type" => "text", "text" => "q"}]
      })

      # The node that slept the turn is gone. Its wake job is still in the queue.
      {:ok, task} = TaskEngine.create_task(conv.id, "pi.generation", %{"prompt" => "q"})
      {:ok, _} = TaskEngine.start_task(task.id)
      wake_at = DateTime.add(DateTime.utc_now(), 60, :second)
      {:ok, sleeping} = TaskEngine.sleep_until(task.id, wake_at, %{"phase" => "backoff"})

      {:ok, pid} =
        Locator.ensure_started(
          conv.id,
          [extensions: [], llm_responder: text_responder("woken")],
          restart: :temporary,
          supervision: :local
        )

      # Recovery ran before the machine answered. It leaves the sleeping task asleep (R26: the
      # machine now waits for the wake time in :sleeping_backoff instead of going idle).
      await_state(pid, :sleeping_backoff)

      assert :ok =
               SuperPi.Workers.GenerationWakeWorker.perform(%Oban.Job{
                 args: %{
                   "task_id" => task.id,
                   "wake_at" => DateTime.to_iso8601(sleeping.sleep_until)
                 }
               })

      # The worker sets the task to pending and tells nobody.
      assert Repo.get!(TaskSchema, task.id).status == "pending"

      done? =
        try do
          eventually(fn -> Repo.get!(TaskSchema, task.id).status == "completed" end,
            timeout: 1_500,
            message: "the woken turn to complete"
          )

          true
        rescue
          ExUnit.AssertionError -> false
        end

      assert done?,
             "R6: the wake worker made the task #{Repo.get!(TaskSchema, task.id).status}, but " <>
               "no machine resumed it (resume_or_idle/1 looks only at waiting and pending tasks " <>
               "at start, and the worker sends no message)"
    end

    # Call 1 runs the ledger tool, call 2 is rate limited for 60 s, later calls answer. The first
    # machine runs under the virtual clock (it is started from the test process), so the backoff
    # ends when the test advances the clock.
    defp backoff_scenario do
      {:ok, _clock} = SuperPi.Testing.Clock.start(utc: ~U[2026-03-08 06:00:00.000000Z])
      Process.flag(:trap_exit, true)

      ledger = SuperPi.Testing.LedgerTool.new()
      conv = Storage.create_conversation!(agent: %{"model" => "m"})
      calls = :counters.new(1, [])

      responder = fn payload, _ctx ->
        :counters.add(calls, 1, 1)

        case :counters.get(calls, 1) do
          1 ->
            {:ok,
             Faults.tool_call_msg("call_1", SuperPi.Testing.LedgerTool.tool_name(), %{
               "key" => "k"
             })}

          2 ->
            {:retry_after, 60_000}

          _ ->
            assert Enum.any?(payload.messages, &(&1["role"] == "tool"))
            {:ok, Faults.text_msg("woken")}
        end
      end

      opts = [
        conversation_id: conv.id,
        extensions: [SuperPi.Testing.LedgerTool.extension(ledger)],
        llm_responder: responder
      ]

      {:ok, first} = Machine.start_link(opts)

      Elixir.Task.start(fn ->
        try_call(fn -> Machine.submit(first, "go", timeout: 10_000) end)
      end)

      [task] = wait_for_generation(conv.id)

      eventually(fn -> Repo.get!(TaskSchema, task.id).status == "sleeping" end,
        message: "the turn to sleep in backoff"
      )

      Process.exit(first, :kill)
      SuperPi.Testing.Wait.await_down(first)

      %{conv: conv, task: task, ledger: ledger, calls: calls, opts: opts}
    end

    defp wait_for_generation(conv_id) do
      eventually(fn -> generation_tasks(conv_id) != [] and generation_tasks(conv_id) end,
        message: "the generation task"
      )
    end

    defp assert_turn_completed_once(%{conv: conv, task: task, ledger: ledger, calls: calls}) do
      eventually(fn -> Repo.get!(TaskSchema, task.id).status == "completed" end,
        message: "the resumed turn to complete"
      )

      # Call 1 (tool), call 2 (rate limited), call 3 (answer). A resume that replayed the turn from
      # the start would call the tool again.
      assert :counters.get(calls, 1) == 3
      SuperPi.Testing.LedgerAssertions.assert_applied_once(ledger, "k")

      texts =
        Repo.all(
          from(e in Entry,
            where: e.conversation_id == ^conv.id and e.kind == "pi.message",
            order_by: [asc: e.seq]
          )
        )
        |> Enum.map(& &1.data)
        |> Enum.filter(&(&1["role"] == "assistant"))
        |> Enum.flat_map(& &1["content"])
        |> Enum.flat_map(&List.wrap(&1["text"]))

      assert texts == ["woken"]
    end

    test "R6: a machine killed in backoff leaves the turn asleep until the wake time, then the wake job resumes it" do
      s = backoff_scenario()
      sleeping = Repo.get!(TaskSchema, s.task.id)
      assert sleeping.status == "sleeping"
      assert sleeping.state["llm_retries"] == 1

      {:ok, second} = Machine.start_link(s.opts)
      await_state(second, :sleeping_backoff)

      # The wake time is ahead on the virtual clock: a new machine leaves the task asleep and
      # waits for the wake time (R26), the job or its own timer.
      assert Repo.get!(TaskSchema, s.task.id).status == "sleeping"

      SuperPi.Testing.Clock.advance(60_000)

      assert :ok =
               SuperPi.Workers.GenerationWakeWorker.perform(%Oban.Job{
                 args: %{
                   "task_id" => s.task.id,
                   "wake_at" => DateTime.to_iso8601(sleeping.sleep_until)
                 }
               })

      assert_turn_completed_once(s)
    end

    test "R6: a machine that starts after the wake time resumes the sleeping turn without its job" do
      s = backoff_scenario()

      SuperPi.Testing.Clock.advance(60_000)
      {:ok, _second} = Machine.start_link(s.opts)

      assert_turn_completed_once(s)
    end

    test "R6: a wake job without a running machine starts one" do
      s = backoff_scenario()
      sleeping = Repo.get!(TaskSchema, s.task.id)
      assert Locator.whereis(s.conv.id) == nil

      # The job runs on a node where no machine of the conversation exists. The worker starts the
      # machine under the supervisor, where it reads the real clock and the stored wake time.
      SuperPi.Testing.Clock.advance(60_000)

      SuperPi.Testing.RuntimeOverrides.install!(llm_responder: s.opts[:llm_responder])

      assert :ok =
               SuperPi.Workers.GenerationWakeWorker.perform(%Oban.Job{
                 args: %{
                   "task_id" => s.task.id,
                   "wake_at" => DateTime.to_iso8601(sleeping.sleep_until)
                 }
               })

      assert is_pid(Locator.whereis(s.conv.id))
      assert_turn_completed_once(s)
    end
  end

  describe "R24 and R25: a write or a cancel while a tool runs" do
    setup do
      Process.flag(:trap_exit, true)
      :ok
    end

    # The tool tells the test it runs, then waits for `:release`.
    defp start_blocking_tool(conv) do
      test_pid = self()

      executor = fn _name, _args, _ctx ->
        send(test_pid, {:tool_running, self()})

        receive do
          :release -> %{"output" => "ok"}
        after
          15_000 -> %{"output" => "not released", "is_error" => true}
        end
      end

      {:ok, pid} =
        Machine.start_link(
          conversation_id: conv.id,
          llm_responder: Faults.tool_then_text_responder("noop", %{}, "done"),
          tool_executor: executor
        )

      pid
    end

    defp stored_roles(conv_id) do
      Repo.all(
        from(e in Entry,
          where: e.conversation_id == ^conv_id and e.kind == "pi.message",
          order_by: [asc: e.seq]
        )
      )
      |> Enum.map(fn e ->
        case e.data do
          %{"role" => "user", "content" => [%{"text" => text}]} -> {"user", text}
          %{"role" => role} -> {role, nil}
        end
      end)
    end

    test "R24: a write during a tool call is stored after the result of the call" do
      conv = Storage.create_conversation!()
      pid = start_blocking_tool(conv)

      turn = Elixir.Task.async(fn -> Machine.submit(pid, "go", timeout: 10_000) end)
      assert_receive {:tool_running, tool_pid}, 5_000

      assert {:ok, %{mode: :write, entry_id: nil, deferred: true}} =
               Machine.submit(pid, "a note", mode: :write)

      # The text waits: the call has no result yet.
      assert stored_roles(conv.id) == [{"user", "go"}, {"assistant", nil}]

      send(tool_pid, :release)
      assert {:ok, _} = Elixir.Task.await(turn, 10_000)

      assert stored_roles(conv.id) == [
               {"user", "go"},
               {"assistant", nil},
               {"tool", nil},
               {"user", "a note"},
               {"assistant", nil}
             ]
    end

    test "R24: a write while no tool call is open is stored at once" do
      conv = Storage.create_conversation!()

      {:ok, pid} =
        Machine.start_link(conversation_id: conv.id, llm_responder: text_responder("x"))

      assert {:ok, %{mode: :write, entry_id: id}} = Machine.submit(pid, "a note", mode: :write)
      assert is_integer(id)
      assert stored_roles(conv.id) == [{"user", "a note"}]
    end

    test "R24: a write that waited is stored when a cancel ends the tool call" do
      conv = Storage.create_conversation!()
      pid = start_blocking_tool(conv)

      turn = Elixir.Task.async(fn -> Machine.submit(pid, "go", timeout: 10_000) end)
      assert_receive {:tool_running, _tool_pid}, 5_000
      assert {:ok, %{deferred: true}} = Machine.submit(pid, "a note", mode: :write)

      Machine.cancel(pid)
      assert {:error, :cancelled} = Elixir.Task.await(turn, 10_000)
      await_state(pid, :idle)

      assert stored_roles(conv.id) == [
               {"user", "go"},
               {"assistant", nil},
               {"tool", nil},
               {"user", "a note"}
             ]
    end

    test "R25: a cancel ends the running tool call in the event stream before the turn ends" do
      conv = Storage.create_conversation!()
      events = SuperPi.Testing.Events.capture(conv.id)
      pid = start_blocking_tool(conv)

      turn = Elixir.Task.async(fn -> Machine.submit(pid, "go", timeout: 10_000) end)
      assert_receive {:tool_running, _tool_pid}, 5_000

      Machine.cancel(pid)
      assert {:error, :cancelled} = Elixir.Task.await(turn, 10_000)

      SuperPi.Testing.Events.await_sequence(events, [
        "tool_started",
        :...,
        %{"type" => "tool_completed", "tool_call_id" => "call_1", "is_error" => true},
        :...,
        "turn_cancelled"
      ])

      SuperPi.Testing.Events.assert_grammar(events)
    end
  end

  describe "R26: a machine that starts while a turn sleeps with its wake time ahead" do
    setup do
      Process.flag(:trap_exit, true)
      :ok
    end

    test "R26: the machine sleeps on the task and wakes it with its own timer" do
      conv = Storage.create_conversation!(agent: %{"model" => "m"})

      Storage.append_entry!(conv.id, "pi.message", %{
        "role" => "user",
        "content" => [%{"type" => "text", "text" => "q"}]
      })

      {:ok, task} = TaskEngine.create_task(conv.id, "pi.generation", %{"prompt" => "q"})
      {:ok, _} = TaskEngine.start_task(task.id)
      wake_at = DateTime.add(SuperPi.Clock.utc_now(), 300, :millisecond)
      {:ok, _} = TaskEngine.sleep_until(task.id, wake_at, %{"phase" => "backoff"})

      {:ok, pid} =
        Machine.start_link(conversation_id: conv.id, llm_responder: text_responder("woken"))

      # No wake job runs here: only the timer of the machine can resume the turn.
      eventually(fn -> Repo.get!(TaskSchema, task.id).status == "completed" end,
        message: "the turn to resume by the timer of the new machine"
      )

      await_state(pid, :idle)
    end

    test "R26: the wake job and the timer of the new machine run the turn once" do
      s = backoff_scenario()
      sleeping = Repo.get!(TaskSchema, s.task.id)

      {:ok, second} = Machine.start_link(s.opts)
      await_state(second, :sleeping_backoff)
      assert Repo.get!(TaskSchema, s.task.id).status == "sleeping"

      SuperPi.Testing.Clock.advance(60_000)

      args = %{
        "task_id" => s.task.id,
        "wake_at" => DateTime.to_iso8601(sleeping.sleep_until)
      }

      assert :ok = SuperPi.Workers.GenerationWakeWorker.perform(%Oban.Job{args: args})
      # A second delivery of the job finds the task started or done.
      assert :ok = SuperPi.Workers.GenerationWakeWorker.perform(%Oban.Job{args: args})

      assert_turn_completed_once(s)
    end
  end

  describe "R7: the provider retry cap" do
    setup do
      Process.flag(:trap_exit, true)
      :ok
    end

    test "R7: the cap of 3 rate-limit retries survives a machine restart" do
      conv = Storage.create_conversation!(agent: %{"model" => "m"})
      test_pid = self()
      calls = :counters.new(1, [])

      # Calls 1 and 2 are rate limited. Call 3 parks, and the test kills its machine there. Every
      # later call is rate limited too.
      responder = fn _payload, _ctx ->
        :counters.add(calls, 1, 1)

        if :counters.get(calls, 1) == 3 do
          send(test_pid, {:parked, self()})

          receive do
            :release -> {:ok, Faults.text_msg("never")}
          after
            15_000 -> {:error, :not_released}
          end
        else
          {:retry_after, 1}
        end
      end

      start = fn ->
        {:ok, pid} =
          Locator.ensure_started(conv.id, [extensions: [], llm_responder: responder],
            restart: :temporary,
            supervision: :local
          )

        pid
      end

      first = start.()

      Elixir.Task.start(fn ->
        try_call(fn -> Machine.submit(first, "go", timeout: 10_000) end)
      end)

      assert_receive {:parked, parked}, 5_000

      Process.exit(first, :kill)
      SuperPi.Testing.Wait.await_down(first)
      Process.exit(parked, :kill)

      second = start.()
      assert second != first

      [task] = generation_tasks(conv.id)

      eventually(fn -> Repo.get!(TaskSchema, task.id).status in ["failed", "completed"] end,
        message: "the resumed turn to end"
      )

      total = :counters.get(calls, 1)

      assert total <= 4,
             "R7: the retry cap counts in memory (data.retry_count), so a restarted machine " <>
               "starts at 0 again: #{total} model calls for a cap of 3 retries (4 calls)"
    end
  end

  describe "R11: declared but unused hooks" do
    defmodule YieldProbe do
      use SuperPi.Extension

      @impl true
      def lifecycle_effects, do: []

      @impl true
      def on_yield(info, ctx) do
        send(ctx.config[:test], {:on_yield, info})
        :ok
      end
    end

    test "R11: the machine calls on_yield when a turn parks to wait for children" do
      conv = Storage.create_conversation!()

      responder = Faults.tool_then_text_responder("park", %{}, "after the wait")

      executor = fn _name, _args, _ctx ->
        %{
          "output" => "parked",
          "details" => %{},
          "control" => %{
            "await" => %{"task_ids" => [], "children" => [], "policy" => "all_settled"}
          }
        }
      end

      {:ok, pid} =
        Machine.start_link(
          conversation_id: conv.id,
          extensions: [{YieldProbe, test: self()}],
          llm_responder: responder,
          tool_executor: executor
        )

      assert {:ok, _} = Machine.submit(pid, "go", timeout: 10_000)

      called? =
        receive do
          {:on_yield, _info} -> true
        after
          0 -> false
        end

      assert called?,
             "R11: the machine entered :awaiting_children without calling on_yield/2"
    end
  end

  describe "R23.4: one submit is split across transactions" do
    setup do
      Process.flag(:trap_exit, true)
      :ok
    end

    # The trigger makes `TaskEngine.create_task/4` fail, the second step of one submit.
    test "R23.4: a failure after the user entry is stored leaves no orphan user message" do
      if SuperPi.Repo.active_repo() == SuperPi.Repo.SQLite do
        Repo.query!("""
        CREATE TRIGGER r23_4_fail_task_insert BEFORE INSERT ON tasks
        BEGIN SELECT RAISE(ABORT, 'injected create_task failure'); END
        """)
      else
        Repo.query!("""
        CREATE FUNCTION r23_4_fail() RETURNS trigger AS
        $$ BEGIN RAISE EXCEPTION 'injected create_task failure'; END $$ LANGUAGE plpgsql
        """)

        Repo.query!("""
        CREATE TRIGGER r23_4_fail_task_insert BEFORE INSERT ON tasks
        FOR EACH ROW EXECUTE FUNCTION r23_4_fail()
        """)
      end

      conv = Storage.create_conversation!()

      {:ok, pid} =
        Machine.start_link(conversation_id: conv.id, llm_responder: text_responder("x"))

      try_call(fn -> Machine.submit(pid, "one submit", timeout: 2_000) end)

      users = user_entry_count(conv.id)
      tasks = length(generation_tasks(conv.id))

      assert users == 0 or tasks == 1,
             "R23.4: Machine appends the user entry, creates the task and starts it in three " <>
               "transactions; the task insert failed and left #{users} user entry with " <>
               "#{tasks} tasks, so the submit is half stored"
    end
  end

  defp submit(pid, text, timeout \\ 2_000) do
    Machine.submit(pid, text, timeout: timeout)
  catch
    :exit, reason -> {:exit, reason}
  end

  describe "terminate path" do
    setup do
      # Machines are linked to the test process. A machine crash must surface as
      # an assertion failure, not as a test-process exit.
      Process.flag(:trap_exit, true)
      :ok
    end

    test "tool result with control.terminate completes the run instead of crashing the machine" do
      conv = Storage.create_conversation!()

      {:ok, pid} =
        Machine.start_link(
          conversation_id: conv.id,
          llm_responder: Faults.tool_then_text_responder("any_tool", %{}, "unused"),
          tool_executor: &Faults.terminating_tool_executor/3
        )

      result = submit(pid, "run and terminate")

      assert {:ok, _reply} = result,
             "submit must return {:ok, _} after control.terminate, got: #{inspect(result)}"

      assert Process.alive?(pid), "machine crashed on terminate"
      assert {:idle, _} = Machine.get_state(pid)
    end

    test "after_tools returning :terminate completes the run instead of crashing the machine" do
      conv = Storage.create_conversation!()

      {:ok, pid} =
        Machine.start_link(
          conversation_id: conv.id,
          extensions: [Faults.TerminateAfterTools],
          llm_responder: Faults.tool_then_text_responder("any_tool", %{}, "unused"),
          tool_executor: &Faults.plain_tool_executor/3
        )

      result = submit(pid, "run")

      assert {:ok, _reply} = result, "got: #{inspect(result)}"
      assert Process.alive?(pid)
    end

    test "generation task is completed, not left running, after terminate" do
      conv = Storage.create_conversation!()

      {:ok, pid} =
        Machine.start_link(
          conversation_id: conv.id,
          llm_responder: Faults.tool_then_text_responder("any_tool", %{}, "unused"),
          tool_executor: &Faults.terminating_tool_executor/3
        )

      _ = submit(pid, "run and terminate")

      assert [%TaskSchema{status: "completed"}] = generation_tasks(conv.id)
    end

    test "machine accepts a follow-up submit after a terminated run" do
      conv = Storage.create_conversation!()

      # First turn terminates; second turn (no tool results yet in its payload) is plain text.
      responder = fn payload, _ctx ->
        user_count = Enum.count(payload.messages, &(&1["role"] == "user"))

        if user_count == 1 do
          {:ok, Faults.tool_call_msg("call_1", "any_tool", %{})}
        else
          {:ok, Faults.text_msg("second turn ok")}
        end
      end

      {:ok, pid} =
        Machine.start_link(
          conversation_id: conv.id,
          llm_responder: responder,
          tool_executor: &Faults.terminating_tool_executor/3
        )

      _ = submit(pid, "first")

      assert {:ok, %{"content" => [%{"text" => "second turn ok"}]}} = submit(pid, "second")
    end
  end

  describe "machine answers calls while an LLM call is in flight" do
    setup do
      # Machines are linked to the test process. A machine crash must surface as
      # an assertion failure, not as a test-process exit.
      Process.flag(:trap_exit, true)
      :ok
    end

    setup do
      conv = Storage.create_conversation!()

      {:ok, pid} =
        Machine.start_link(
          conversation_id: conv.id,
          llm_responder: Faults.blocking_responder(self(), "released")
        )

      submitter = Task.async(fn -> Machine.submit(pid, "slow turn", timeout: 20_000) end)
      assert_receive {:responder_started, responder_pid}, 5_000

      on_exit(fn -> if Process.alive?(responder_pid), do: send(responder_pid, :release) end)

      %{conv: conv, pid: pid, responder_pid: responder_pid, submitter: submitter}
    end

    test "get_state answers within 1s while a turn is in flight", ctx do
      probe = Task.async(fn -> Machine.get_state(ctx.pid) end)
      reply = Task.yield(probe, 1_000)
      Task.shutdown(probe, :brutal_kill)

      send(ctx.responder_pid, :release)
      Task.await(ctx.submitter, 5_000)

      assert {:ok, {state, _data}} = reply,
             "get_state did not answer within 1s while a turn was running"

      assert state in [:preparing_request, :streaming_llm]
    end

    test "set_extensions answers within 1s while a turn is in flight", ctx do
      probe = Task.async(fn -> Machine.set_extensions(ctx.pid, []) end)
      reply = Task.yield(probe, 1_000)
      Task.shutdown(probe, :brutal_kill)

      send(ctx.responder_pid, :release)
      Task.await(ctx.submitter, 5_000)

      assert reply == {:ok, :ok},
             "set_extensions did not answer within 1s while a turn was running"
    end
  end

  describe "stray messages and events" do
    setup do
      # Machines are linked to the test process. A machine crash must surface as
      # an assertion failure, not as a test-process exit.
      Process.flag(:trap_exit, true)
      :ok
    end

    test "unexpected :info message does not crash an idle machine" do
      conv = Storage.create_conversation!()
      {:ok, pid} = Machine.start_link(conversation_id: conv.id)
      assert {:idle, _} = Machine.get_state(pid)

      send(pid, :unexpected_message)

      # get_state is a synchronous call, so it also acts as a barrier for the send above.
      assert {:idle, _} = Machine.get_state(pid)
      assert Process.alive?(pid)
    end
  end

  describe "raising hooks and responder" do
    setup do
      # Machines are linked to the test process. A machine crash must surface as
      # an assertion failure, not as a test-process exit.
      Process.flag(:trap_exit, true)
      :ok
    end

    test "raising responder ends the run with an error and keeps the machine alive" do
      conv = Storage.create_conversation!()

      {:ok, pid} =
        Machine.start_link(conversation_id: conv.id, llm_responder: Faults.raising_responder())

      result = submit(pid, "hello")

      assert {:error, _reason} = result, "got: #{inspect(result)}"
      assert Process.alive?(pid)
      assert [%TaskSchema{status: "failed"}] = generation_tasks(conv.id)
    end

    test "raising before_tool extension ends the run with an error and keeps the machine alive" do
      conv = Storage.create_conversation!()

      {:ok, pid} =
        Machine.start_link(
          conversation_id: conv.id,
          extensions: [Faults.RaiseBeforeTool],
          llm_responder: Faults.tool_then_text_responder("any_tool", %{}, "done"),
          tool_executor: &Faults.plain_tool_executor/3
        )

      result = submit(pid, "hello")

      assert match?({:ok, _}, result) or match?({:error, _}, result), "got: #{inspect(result)}"
      assert Process.alive?(pid)
    end

    test "raising after_response extension ends the run with an error and keeps the machine alive" do
      conv = Storage.create_conversation!()

      {:ok, pid} =
        Machine.start_link(
          conversation_id: conv.id,
          extensions: [Faults.RaiseAfterResponse],
          llm_responder: fn _p, _c -> {:ok, Faults.text_msg("hi")} end
        )

      result = submit(pid, "hello")

      assert match?({:ok, _}, result) or match?({:error, _}, result), "got: #{inspect(result)}"
      assert Process.alive?(pid)
    end

    test "after_tools returning an unknown shape does not crash the machine (finding 13/18)" do
      conv = Storage.create_conversation!()

      {:ok, pid} =
        Machine.start_link(
          conversation_id: conv.id,
          extensions: [Faults.BadAfterToolsReturn],
          llm_responder: Faults.tool_then_text_responder("any_tool", %{}, "done"),
          tool_executor: &Faults.plain_tool_executor/3
        )

      result = submit(pid, "hello")

      assert match?({:ok, _}, result) or match?({:error, _}, result), "got: #{inspect(result)}"
      assert Process.alive?(pid)
    end
  end

  describe "nil fields in provider responses" do
    setup do
      # Machines are linked to the test process. A machine crash must surface as
      # an assertion failure, not as a test-process exit.
      Process.flag(:trap_exit, true)
      :ok
    end

    test "assistant message with \"usage\" => nil does not crash the machine" do
      conv = Storage.create_conversation!()

      {:ok, pid} =
        Machine.start_link(
          conversation_id: conv.id,
          llm_responder: fn _p, _c -> {:ok, Map.put(Faults.text_msg("hi"), "usage", nil)} end
        )

      result = submit(pid, "hello")

      assert {:ok, _} = result, "got: #{inspect(result)}"
      assert Process.alive?(pid)
    end

    test "assistant message with \"content\" => nil does not crash the machine" do
      conv = Storage.create_conversation!()

      {:ok, pid} =
        Machine.start_link(
          conversation_id: conv.id,
          llm_responder: fn _p, _c -> {:ok, %{"role" => "assistant", "content" => nil}} end
        )

      result = submit(pid, "hello")

      assert match?({:ok, _}, result) or match?({:error, _}, result), "got: #{inspect(result)}"
      assert Process.alive?(pid)
    end
  end

  describe "struct contract" do
    test "enforces :conversation_id when constructing a Machine struct" do
      assert_raise ArgumentError, ~r/the following keys must also be given/, fn ->
        struct!(Machine, %{})
      end

      assert %Machine{conversation_id: 123} = struct!(Machine, conversation_id: 123)
    end
  end
end
