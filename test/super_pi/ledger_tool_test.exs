defmodule SuperPi.Testing.LedgerToolTest do
  @moduledoc """
  The ledger tool, and what a machine does with a side effect that committed before a kill.
  """
  use SuperPi.DataCase, async: false

  # The durable invariants hold when each test ends (`SuperPi.Testing.Invariants`).
  @moduletag :invariants

  import SuperPi.Testing.LedgerAssertions
  import SuperPi.Testing.Wait, only: [await_down: 1, await_state: 2, eventually: 2]

  alias SuperPi.Conversation.{Locator, Machine}
  alias SuperPi.Durable.Storage
  alias SuperPi.Durable.Schemas.{Entry, Task}
  alias SuperPi.Testing.LedgerTool
  alias SuperPi.TestSupport.Faults

  # Calls `ledger_apply` for `key` once, then answers `final`. `seen` gets the tool results that
  # the model sees on its second request, so a test can show what the model is told.
  defp apply_once_responder(key, final, seen \\ nil) do
    fn payload, _ctx ->
      tool_results = Enum.filter(payload.messages, &(&1["role"] == "tool"))

      if tool_results == [] do
        {:ok, Faults.tool_call_msg("call_1", "ledger_apply", %{"key" => key})}
      else
        if seen, do: send(seen, {:tool_results, tool_results})
        {:ok, Faults.text_msg(final)}
      end
    end
  end

  defp start_machine(conv, ledger, ledger_opts, responder) do
    opts = [extensions: [LedgerTool.extension(ledger, ledger_opts)], llm_responder: responder]
    {:ok, pid} = Locator.ensure_started(conv.id, opts, restart: :temporary, supervision: :local)
    pid
  end

  defp assistant_texts(conv) do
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
  end

  describe "ledger_apply" do
    test "a turn that calls the tool once applies the key once and reports the count" do
      ledger = LedgerTool.new()
      conv = Storage.create_conversation!(agent: %{"model" => "m"})
      test_pid = self()

      pid = start_machine(conv, ledger, [], apply_once_responder("k1", "done", test_pid))
      assert {:ok, _} = Machine.submit(pid, "go", timeout: 10_000)

      assert_applied_once(ledger, "k1")
      assert [{conv_id, "call_1", "k1"}] = LedgerTool.applied(ledger, "k1")
      assert conv_id == conv.id
      assert_receive {:tool_results, [%{"is_error" => false, "content" => content}]}
      assert inspect(content) =~ "applied k1 1 time(s)"
    end

    test "assert_applied_once fails for a key that was never applied and for one applied twice" do
      ledger = LedgerTool.new()

      assert_raise ExUnit.AssertionError, ~r/applied 0 times/, fn ->
        assert_applied_once(ledger, "never")
      end

      :ets.insert(ledger.table, [{1, "a", "twice"}, {1, "b", "twice"}])

      assert_raise ExUnit.AssertionError, ~r/applied 2 times/, fn ->
        assert_applied_once(ledger, "twice")
      end
    end

    test "fail_on_call fails the nth call before the side effect and leaves the ledger unchanged" do
      ledger = LedgerTool.new()
      conv = Storage.create_conversation!(agent: %{"model" => "m"})
      test_pid = self()

      pid =
        start_machine(
          conv,
          ledger,
          [fail_on_call: 1],
          apply_once_responder("k2", "done", test_pid)
        )

      assert {:ok, _} = Machine.submit(pid, "go", timeout: 10_000)

      assert_receive {:tool_results, [%{"is_error" => true, "content" => content}]}
      assert inspect(content) =~ "injected failure on call 1"
      assert LedgerTool.count(ledger, "k2") == 0
    end

    test "crash_after_effect records the side effect and a crashed tool result" do
      ledger = LedgerTool.new()
      conv = Storage.create_conversation!(agent: %{"model" => "m"})
      test_pid = self()

      pid =
        start_machine(
          conv,
          ledger,
          [crash_after_effect: true],
          apply_once_responder("k3", "done", test_pid)
        )

      assert {:ok, _} = Machine.submit(pid, "go", timeout: 10_000)

      # The effect committed, yet the model is told that the call failed.
      assert_applied_once(ledger, "k3")
      assert_receive {:tool_results, [%{"is_error" => true}]}
    end

    test "block holds the tool until release" do
      ledger = LedgerTool.new()
      conv = Storage.create_conversation!(agent: %{"model" => "m"})

      pid =
        start_machine(
          conv,
          ledger,
          [block: {:before_effect, self()}],
          apply_once_responder("k4", "done")
        )

      turn = Elixir.Task.async(fn -> Machine.submit(pid, "go", timeout: 10_000) end)
      assert_receive {:ledger_blocked, :before_effect, "k4", tool_pid}, 5_000
      assert LedgerTool.count(ledger, "k4") == 0

      send(tool_pid, :release)
      assert {:ok, _} = Elixir.Task.await(turn, 10_000)
      assert_applied_once(ledger, "k4")
    end
  end

  describe "a machine killed after the side effect" do
    test "the resumed turn does not apply the key again" do
      ledger = LedgerTool.new()
      conv = Storage.create_conversation!(agent: %{"model" => "m"})
      test_pid = self()

      # The first machine blocks after the effect, and a test kills it there. The second machine
      # resumes the turn; its model sees the tool result and answers.
      first =
        start_machine(
          conv,
          ledger,
          [block: {:after_effect, test_pid}],
          apply_once_responder("kill-key", "first answer")
        )

      Elixir.Task.start(fn -> catch_exit(Machine.submit(first, "go", timeout: 10_000)) end)
      assert_receive {:ledger_blocked, :after_effect, "kill-key", _tool_pid}, 5_000
      assert_applied_once(ledger, "kill-key")

      Process.exit(first, :kill)
      await_down(first)

      second =
        start_machine(
          conv,
          ledger,
          [],
          apply_once_responder("kill-key", "resumed answer", test_pid)
        )

      eventually(
        fn -> "resumed answer" in assistant_texts(conv) end,
        message: "the resumed turn to answer"
      )

      await_state(second, :idle)
      assert [%Task{status: "completed"}] = turn_tasks(conv)

      # The machine does not run the call of the dead turn again. What the model does with the
      # "interrupted" result is its own choice: this model answers.
      assert_receive {:tool_results, [%{"is_error" => true, "content" => content}]}
      assert inspect(content) =~ "interrupted"
      assert_applied_once(ledger, "kill-key")
    end

    # The tool committed before the kill, yet the resumed turn shows the model a result that says
    # "the turn was interrupted" (`Context.repair_tool_pairs/1`). A model that reads that as
    # "not done" calls the tool again: the effect is at most once per BEAM execution of the tool,
    # and at least once from the model's view. This test is the plain wish: a model that retries
    # still gets the effect once. It fails today, the second call applies the key again.
    @tag :known_bug
    test "a model that retries after the interrupted result does not apply the key twice" do
      ledger = LedgerTool.new()
      conv = Storage.create_conversation!(agent: %{"model" => "m"})
      test_pid = self()

      first =
        start_machine(
          conv,
          ledger,
          [block: {:after_effect, test_pid}],
          apply_once_responder("retry-key", "first answer")
        )

      Elixir.Task.start(fn -> catch_exit(Machine.submit(first, "go", timeout: 10_000)) end)
      assert_receive {:ledger_blocked, :after_effect, "retry-key", _tool_pid}, 5_000
      Process.exit(first, :kill)
      await_down(first)

      # Calls the tool again when the only result it sees is the repaired "interrupted" one.
      retrying = fn payload, _ctx ->
        tool_results = Enum.filter(payload.messages, &(&1["role"] == "tool"))

        case Enum.map(tool_results, & &1["details"]) do
          [%{"repaired" => true}] ->
            {:ok, Faults.tool_call_msg("call_2", "ledger_apply", %{"key" => "retry-key"})}

          _ ->
            {:ok, Faults.text_msg("retried")}
        end
      end

      start_machine(conv, ledger, [], retrying)
      eventually(fn -> "retried" in assistant_texts(conv) end, message: "the retried turn")

      assert_applied_once(ledger, "retry-key")
    end
  end

  defp turn_tasks(conv) do
    Repo.all(from(t in Task, where: t.conversation_id == ^conv.id and t.kind == "pi.generation"))
  end
end
