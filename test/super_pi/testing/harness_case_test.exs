defmodule SuperPi.Testing.HarnessCaseTest do
  use SuperPi.Testing.HarnessCase, harness: SampleHarness.Triage

  alias SuperPi.Testing.HarnessCase
  alias SuperPi.Testing.ScriptedLLM

  defp todo(text), do: tool_call("todo", %{"action" => "add", "text" => text})

  describe "submit/2" do
    test "returns the events of the turn, with its status and turn id" do
      script_llm([text("hello")])
      {:ok, turn} = submit("hi")

      assert turn.status == :completed
      assert is_integer(turn.turn_id)
      assert turn.conversation_id == conversation_id()
      assert Enum.any?(turn.events, &(&1["type"] == "turn_started"))
      assert final_text() == "hello"
    end

    test "a second turn gets only its own events" do
      script_llm([text("one"), text("two")])
      {:ok, first} = submit("a")
      {:ok, second} = submit("b")

      assert first.turn_id != second.turn_id
      assert Enum.all?(second.events, &(&1["turn_id"] in [nil, second.turn_id]))
      assert length(events()) > length(first.events) + length(second.events) - 1
    end

    test "a script that runs dry ends the turn with an error" do
      {:ok, turn} = submit("anything")

      assert turn.status == :error
    end

    test "a function step answers by request content" do
      script_llm([
        fn payload ->
          if inspect(payload.messages) =~ "ping", do: text("pong"), else: text("?")
        end
      ])

      {:ok, _turn} = submit("ping")
      assert final_text() == "pong"
    end
  end

  describe "submit_async/2" do
    test "returns before the turn ends, and await_turn/1 gets the turn" do
      test = self()

      script_llm([
        fn _payload ->
          send(test, {:model_asked, self()})

          receive do
            :go -> text("late")
          end
        end
      ])

      task = submit_async("slow")
      assert_receive {:model_asked, model}
      refute Enum.any?(events(), &(&1["type"] == "turn_completed"))

      send(model, :go)
      assert {:ok, %{status: :completed}} = await_turn(task)
      assert final_text() == "late"
    end
  end

  describe "the session" do
    test "the clock is virtual and moves only on advance_clock/1" do
      before = SuperPi.Clock.utc_now()
      advance_clock(60_000)

      assert DateTime.diff(SuperPi.Clock.utc_now(), before, :millisecond) == 60_000
    end

    test "kill_machine/0 and restart_machine/0 keep the conversation" do
      script_llm([text("before"), text("after")])
      {:ok, _} = submit("one")
      kill_machine()
      restart_machine()
      {:ok, turn} = submit("two")

      assert turn.status == :completed
      assert final_text() == "after"
      assert length(llm_requests()) == 2
    end

    test "the workspace is an empty directory outside the project" do
      assert File.ls!(workspace()) == []
      refute String.starts_with?(workspace(), File.cwd!())
    end

    test "assert_mode/1 reads the stored execution mode" do
      assert_mode("accept-edits")
      assert_raise ExUnit.AssertionError, fn -> assert_mode("auto") end
    end
  end

  describe "assertions fail when they should" do
    setup do
      script_llm([todo("x"), text("done")])
      {:ok, turn} = submit("go")
      %{turn: turn}
    end

    test "assert_tool_called/3 checks the name and a subset of the arguments", %{turn: turn} do
      assert %{"name" => "todo"} = assert_tool_called(turn, "todo", %{"text" => "x"})

      assert_raise ExUnit.AssertionError, ~r/expected the tool "todo"/, fn ->
        assert_tool_called(turn, "todo", %{"text" => "y"})
      end

      assert_raise ExUnit.AssertionError, fn -> assert_tool_called(turn, "bash") end
    end

    test "refute_tool_called/2", %{turn: turn} do
      refute_tool_called(turn, "bash")
      assert_raise ExUnit.AssertionError, fn -> refute_tool_called(turn, "todo") end
    end

    test "assert_denied/3 fails for a tool that ran", %{turn: turn} do
      assert_raise ExUnit.AssertionError, ~r/expected a denied "todo"/, fn ->
        assert_denied(turn, "todo")
      end
    end

    test "refute_permission_prompt/1 fails on a permission_request" do
      turn = %HarnessCase.Turn{conversation_id: 1, events: [%{"type" => "permission_request"}]}

      assert_raise ExUnit.AssertionError, fn -> refute_permission_prompt(turn) end
    end

    test "tool_result/2 returns the result, and fails when there is none", %{turn: turn} do
      assert %{"is_error" => false} = tool_result(turn, "todo")
      assert_raise ExUnit.AssertionError, fn -> tool_result(turn, "bash") end
    end

    test "assert_transcript_wellformed/1 fails on a broken grammar" do
      turn = %HarnessCase.Turn{
        conversation_id: 1,
        events: [%{"type" => "tool_started", "turn_id" => 1, "tool_call_id" => "c"}]
      }

      assert_raise ExUnit.AssertionError, ~r/event grammar/, fn ->
        assert_transcript_wellformed(turn)
      end
    end
  end

  describe "transcript_problems/1" do
    defp call(id), do: %{"type" => "tool_call", "id" => id, "name" => "todo", "arguments" => %{}}
    defp assistant(parts), do: %{"role" => "assistant", "content" => parts}
    defp result(id), do: %{"role" => "tool", "tool_call_id" => id}
    defp user, do: %{"role" => "user", "content" => []}

    test "accepts calls with one result each, in several rounds" do
      messages = [
        user(),
        assistant([call("a"), call("b")]),
        result("b"),
        result("a"),
        assistant([call("c")]),
        result("c"),
        assistant([%{"type" => "text", "text" => "done"}])
      ]

      assert HarnessCase.transcript_problems(messages) == []
    end

    test "reports a call that has no result, before the next message and at the end" do
      assert HarnessCase.transcript_problems([assistant([call("a")]), user()]) ==
               [{:no_result, "a"}]

      assert HarnessCase.transcript_problems([assistant([call("a")])]) == [{:no_result, "a"}]

      assert HarnessCase.transcript_problems([assistant([call("a")]), assistant([])]) ==
               [{:no_result, "a"}]
    end

    test "reports a result for an unknown call, a second result, and a repeated call id" do
      assert HarnessCase.transcript_problems([result("x")]) == [{:unknown_call, "x"}]

      assert HarnessCase.transcript_problems([assistant([call("a")]), result("a"), result("a")]) ==
               [{:duplicate_result, "a"}]

      assert HarnessCase.transcript_problems([
               assistant([call("a")]),
               result("a"),
               assistant([call("a")]),
               result("a")
             ]) == [{:duplicate_call, "a"}]
    end
  end

  describe "ScriptedLLM" do
    test "takes steps in order and numbers the tool calls over the whole script" do
      script = start_supervised!(ScriptedLLM)

      ScriptedLLM.push(script, [
        [ScriptedLLM.tool_call("a"), ScriptedLLM.tool_call("b")],
        text("c")
      ])

      respond = ScriptedLLM.responder(script)

      assert {:ok, %{"content" => [%{"id" => "call_1"}, %{"id" => "call_2"}]}} =
               respond.(%{}, %{})

      assert {:ok, %{"content" => [%{"text" => "c"}]}} = respond.(%{}, %{})
      assert ScriptedLLM.remaining(script) == 0
      assert {:error, :script_exhausted} = respond.(%{}, %{})
      assert length(ScriptedLLM.payloads(script)) == 3
    end

    test "an {:error, reason} step fails the request" do
      script = start_supervised!({ScriptedLLM, steps: [{:error, :boom}]})

      assert {:error, :boom} = ScriptedLLM.responder(script).(%{}, %{})
    end
  end
end
