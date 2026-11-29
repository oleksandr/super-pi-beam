defmodule SuperPi.Conversation.MachineTest do
  use SuperPi.DataCase, async: false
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
      @tag :known_bug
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

    @tag :known_bug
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

    @tag :known_bug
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

    @tag :known_bug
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
  end

  describe "R6: a sleeping turn" do
    @tag :known_bug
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

      # Recovery ran before the machine answered, and it left the sleeping task alone.
      await_state(pid, :idle)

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
  end

  describe "R7: the provider retry cap" do
    setup do
      Process.flag(:trap_exit, true)
      :ok
    end

    @tag :known_bug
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

    @tag :known_bug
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
             "R11: on_yield was declared (as on_yield/2, the moduledoc says on_yield/3) but " <>
               "the machine entered :awaiting_children without calling it"
    end
  end

  describe "R23.4: one submit is split across transactions" do
    setup do
      Process.flag(:trap_exit, true)
      :ok
    end

    # SQLite only (the default backend of `make test-known-bugs`): the trigger makes
    # `TaskEngine.create_task/4` fail, the second of the three transactions of one submit.
    @tag :known_bug
    test "R23.4: a failure after the user entry is stored leaves no orphan user message" do
      assert SuperPi.Repo.active_repo() == SuperPi.Repo.SQLite

      Repo.query!("""
      CREATE TRIGGER r23_4_fail_task_insert BEFORE INSERT ON tasks
      BEGIN SELECT RAISE(ABORT, 'injected create_task failure'); END
      """)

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
end
