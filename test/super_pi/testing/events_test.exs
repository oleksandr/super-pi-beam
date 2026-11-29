defmodule SuperPi.Testing.EventsTest do
  use SuperPi.DataCase, async: false

  alias SuperPi.Conversation.Machine
  alias SuperPi.Durable.Storage
  alias SuperPi.Event
  alias SuperPi.TestSupport.Faults
  alias SuperPi.Testing.Events
  alias SuperPi.Testing.Spans
  alias SuperPi.Testing.Wait

  defp wire(type, fields \\ %{}), do: Map.merge(%{"type" => type, "turn_id" => 1}, fields)

  describe "capture/1" do
    test "keeps the events of its conversation in order" do
      events = Events.capture(901)

      for ev <- [Event.turn_started(901, 1, 3), Event.text_delta(901, 1, 0, "a")],
          do: Event.publish(ev)

      Event.publish(Event.turn_started(902, 1, 4))
      Event.publish(Event.turn_completed(901, 1, nil, 5))

      assert Events.types(events) == ["turn_started", "text_delta", "turn_completed"]
    end

    test "await_sequence/3 returns when the pattern completes, and raises at the deadline" do
      events = Events.capture(903)

      task =
        Task.async(fn -> Events.await_sequence(events, ["turn_started", "turn_completed"]) end)

      Event.publish(Event.turn_started(903, 1, 1))
      Event.publish(Event.turn_completed(903, 1, nil, 2))
      assert [%{"type" => "turn_started"}, %{"type" => "turn_completed"}] = Task.await(task)

      assert_raise Events.Error, ~r/timed out after 20 ms.*"turn_cancelled"/s, fn ->
        Events.await_sequence(events, ["turn_cancelled"], timeout: 20)
      end
    end

    test "the collector stops with its owner" do
      test = self()

      owner =
        spawn(fn ->
          send(test, {:collector, Events.capture(904).pid})
          Wait.hang()
        end)

      assert_receive {:collector, collector}
      ref = Process.monitor(collector)
      Process.exit(owner, :kill)
      assert_receive {:DOWN, ^ref, :process, ^collector, _reason}
    end
  end

  describe "assert_sequence/2" do
    @log [
      %{"type" => "turn_started", "turn_id" => 1},
      %{"type" => "text_delta", "turn_id" => 1, "delta" => "a"},
      %{"type" => "tool_started", "turn_id" => 1, "name" => "read"},
      %{"type" => "tool_completed", "turn_id" => 1, "name" => "read", "is_error" => false},
      %{"type" => "turn_completed", "turn_id" => 1}
    ]

    test "matches types, maps, predicates and wildcards" do
      assert Events.sequence?(@log, ["turn_started", "text_delta"])
      assert Events.sequence?(@log, ["text_delta", :_, "tool_completed"])
      assert Events.sequence?(@log, ["turn_started", :..., "turn_completed"])
      assert Events.sequence?(@log, [%{"type" => "tool_started", "name" => "read"}])
      assert Events.sequence?(@log, [%{"is_error" => &(&1 == false)}])
      assert Events.sequence?(@log, [&(&1["delta"] == "a")])
      assert Events.sequence?(@log, [])
    end

    test "an element without a wildcard needs the next event" do
      refute Events.sequence?(@log, ["turn_started", "tool_started"])
      refute Events.sequence?(@log, ["turn_completed", "turn_started"])
      refute Events.sequence?(@log, ["turn_completed", :_])
      refute Events.sequence?(@log, [%{"type" => "tool_started", "name" => "write"}])
    end

    test "a failure names the pattern and the types that were recorded" do
      error = assert_raise Events.Error, fn -> Events.assert_sequence(@log, ["turn_error"]) end

      assert error.message =~ ~s("turn_error")
      assert error.message =~ ~s("text_delta")
    end

    test "rejects a pattern with an unknown element" do
      assert_raise ArgumentError, fn -> Events.assert_sequence(@log, [:nope]) end
      assert_raise ArgumentError, fn -> Events.assert_sequence(@log, [1]) end
    end
  end

  describe "check_grammar/2" do
    defp turn(extra \\ []),
      do:
        [wire("turn_started", %{"seq" => 1})] ++ extra ++ [wire("turn_completed", %{"seq" => 2})]

    defp call(id, type, turn_id \\ 1),
      do: wire(type, %{"tool_call_id" => id, "turn_id" => turn_id})

    test "accepts a complete turn with a finished tool call and a blocked one" do
      log =
        turn([call("a", "tool_started"), call("a", "tool_completed"), call("b", "tool_blocked")])

      assert Events.check_grammar(log) == []
    end

    test "the same tool call id in two turns is two calls" do
      log =
        turn([call("a", "tool_started"), call("a", "tool_completed")]) ++
          [wire("turn_started", %{"turn_id" => 2})] ++
          [call("a", "tool_started", 2), call("a", "tool_completed", 2)] ++
          [wire("turn_completed", %{"turn_id" => 2})]

      assert Events.check_grammar(log) == []
    end

    test "reports each broken tool rule" do
      assert [{:tool_unfinished, 1, "a"}] =
               Events.check_grammar(turn([call("a", "tool_started")]))

      assert [{:tool_duplicate_result, 1, "a"}] =
               Events.check_grammar(
                 turn([
                   call("a", "tool_started"),
                   call("a", "tool_completed"),
                   call("a", "tool_completed")
                 ])
               )

      assert [{:tool_result_without_start, 1, "a"}] =
               Events.check_grammar(turn([call("a", "tool_completed")]))

      assert [{:tool_duplicate_start, 1, "a"}] =
               Events.check_grammar(
                 turn([
                   call("a", "tool_started"),
                   call("a", "tool_started"),
                   call("a", "tool_completed")
                 ])
               )

      violations =
        Events.check_grammar(turn([call("a", "tool_started"), call("a", "tool_blocked")]))

      assert {:tool_started_after_block, 1, "a"} in violations
    end

    test "reports each broken turn rule" do
      assert [{:turn_unfinished, 1}] = Events.check_grammar([wire("turn_started")])
      assert [{:turn_end_without_start, 1}] = Events.check_grammar([wire("turn_error")])

      assert [{:turn_duplicate_end, 1}] =
               Events.check_grammar(turn() ++ [wire("turn_cancelled")])

      assert [{:turn_duplicate_start, 1}] =
               Events.check_grammar([wire("turn_started")] ++ turn())

      assert [{:turn_end_before_start, 1}] =
               Events.check_grammar([wire("turn_completed"), wire("turn_started")])
    end

    test "complete: false leaves open turns and tools out" do
      log = [wire("turn_started"), call("a", "tool_started")]
      assert length(Events.check_grammar(log)) == 2
      assert Events.check_grammar(log, complete: false) == []
    end

    test "seq may repeat but not decrease" do
      assert Events.check_grammar([
               wire("turn_started", %{"seq" => 5}),
               wire("turn_completed", %{"seq" => 5})
             ]) == []

      assert [{:seq_decreased, 5, 4}] =
               Events.check_grammar([
                 wire("turn_started", %{"seq" => 5}),
                 wire("turn_completed", %{"seq" => 4})
               ])
    end

    test "assert_grammar/2 raises with the violations" do
      assert_raise Events.Error, ~r/turn_unfinished/, fn ->
        Events.assert_grammar([wire("turn_started")])
      end
    end
  end

  describe "against a real machine" do
    test "a turn with a tool call is a valid, ordered sequence" do
      conv = Storage.create_conversation!()
      events = Events.capture(conv.id)

      {:ok, pid} =
        Machine.start_link(
          conversation_id: conv.id,
          llm_responder: Faults.tool_then_text_responder("read", %{"path" => "x"}, "done"),
          tool_executor: fn _n, _a, _c -> %{"output" => "ok"} end
        )

      {:ok, _} = Machine.submit(pid, "go", timeout: 3_000)

      # submit/3 returns before the machine publishes turn_completed.
      Events.await_sequence(events, ["turn_completed"])

      Events.assert_sequence(events, [
        "turn_started",
        :...,
        %{"type" => "tool_started", "name" => "read"},
        :...,
        %{"type" => "tool_completed", "name" => "read"},
        :...,
        "turn_completed"
      ])

      assert Events.check_grammar(events) == []
    end
  end

  describe "Spans" do
    test "collect/0 and await/2 deliver the spans of a turn" do
      Spans.collect()
      conv = Storage.create_conversation!()

      {:ok, pid} =
        Machine.start_link(
          conversation_id: conv.id,
          llm_responder: fn _p, _c -> {:ok, Faults.text_msg("ok")} end
        )

      {:ok, _} = Machine.submit(pid, "go", timeout: 3_000)
      spans = Spans.await(["super_pi.turn"])

      [turn] = Spans.by_name(spans, "super_pi.turn")
      assert Spans.attributes(turn)["super_pi.conversation.id"] == conv.id
      assert Spans.status_code(turn) == :unset
    end

    test "await/2 names the spans that did not arrive" do
      Spans.collect()

      assert_raise RuntimeError, ~r/timed out waiting for spans \["no.such.span"\]/, fn ->
        Spans.await("no.such.span", timeout: 20)
      end
    end
  end
end
