defmodule SuperPi.EventTest do
  use SuperPi.DataCase, async: false
  use ExUnitProperties

  alias SuperPi.Conversation.Machine
  alias SuperPi.Durable.Storage
  alias SuperPi.Event
  alias SuperPi.Event.Renderer
  alias SuperPi.TestSupport.Faults
  alias SuperPi.Testing.Events
  alias SuperPi.Testing.Wait

  describe "wire form" do
    test "keeps the payload at the top level and adds v and turn_id" do
      wire = 7 |> Event.text_delta(3, 0, "hi") |> Event.to_wire()

      assert %{
               "type" => "text_delta",
               "conversation_id" => 7,
               "turn_id" => 3,
               "index" => 0,
               "delta" => "hi",
               "v" => 1
             } = wire

      assert is_integer(wire["timestamp_ms"])
      refute Map.has_key?(wire, "data")
    end

    test "round-trips through from_wire/1, and reads a map from an older producer" do
      ev = Event.tool_completed(1, 2, "c1", "bash", false, "out")
      assert ev |> Event.to_wire() |> Event.from_wire() == ev

      assert %Event{type: "text_delta", v: 1, turn_id: nil, data: %{"delta" => "x"}} =
               Event.from_wire(%{"type" => "text_delta", "delta" => "x"})
    end

    test "every builder yields a type in the vocabulary" do
      events = [
        Event.turn_started(1, 1, 0),
        Event.turn_completed(1, 1, %{}, 0),
        Event.turn_error(1, 1, :boom, 0),
        Event.turn_cancelled(1, 1, 0),
        Event.text_delta(1, 1, 0, "a"),
        Event.thinking_delta(1, 1, 0, "a"),
        Event.toolcall_delta(1, 1, 0, "{", %{}),
        Event.message_completed(1, 1, "assistant", [], %{}),
        Event.tool_started(1, 1, "c", "n", %{}),
        Event.tool_blocked(1, 1, "c", "n", "r"),
        Event.tool_completed(1, 1, "c", "n", false, ""),
        Event.permission_request(1, 1, %{
          "request_id" => "r",
          "options" => Event.permission_options()
        }),
        Event.ui_request(1, "r", %{"kind" => "questionnaire"}),
        Event.ui_resolved(1, "r", "answered"),
        Event.state_changed(1, 1, "idle"),
        Event.mode_changed(1, "plan", "plan"),
        Event.stream_reset(1, 1, 100),
        Event.compaction_completed(1, 5, "s"),
        Event.usage_updated(1, 1, %{"input_tokens" => 1}),
        Event.plan_updated(1, []),
        Event.notice(1, 1, "info", "m"),
        Event.watch_started(1, 0),
        Event.subagent_started(1, 1, 2, "scout", "find it"),
        Event.subagent_finished(1, 1, 2, "completed", "found")
      ]

      assert Enum.map(events, & &1.type) |> Enum.sort() == Enum.sort(Event.types())
    end

    test "an extension event keeps its payload, and cannot forge the envelope" do
      ev =
        Event.from_extension(5, 9, %{
          "type" => "custom",
          "conversation_id" => 99,
          "turn_id" => 99,
          "x" => 1
        })

      assert %Event{type: "custom", conversation_id: 5, turn_id: 9, data: %{"x" => 1}} = ev
    end

    test "a tool call delta carries the provider's id and name only when it has them" do
      assert %{"id" => "c1", "name" => "read"} =
               1
               |> Event.toolcall_delta(1, 0, "{", %{}, id: "c1", name: "read")
               |> Event.to_wire()

      wire = 1 |> Event.toolcall_delta(1, 0, "{", %{}) |> Event.to_wire()
      refute Map.has_key?(wire, "id")
      refute Map.has_key?(wire, "name")
    end

    test "turn_error formats a non-binary reason" do
      assert %{"error" => ":boom"} = 1 |> Event.turn_error(1, :boom, 0) |> Event.to_wire()
    end
  end

  describe "the machine publishes the turn" do
    setup do
      conv = Storage.create_conversation!()
      {:ok, conv: conv, events: Events.capture(conv.id)}
    end

    test "turn_started, message_completed, usage_updated and turn_completed, all with the turn id",
         %{conv: conv, events: events} do
      {:ok, pid} =
        Machine.start_link(
          conversation_id: conv.id,
          llm_responder: fn _p, _c -> {:ok, Faults.text_msg("hello")} end
        )

      {:ok, _} = Machine.submit(pid, "hi", timeout: 3_000)

      log = Events.await_sequence(events, ["turn_completed"])

      Events.assert_sequence(events, [
        "turn_started",
        :...,
        "usage_updated",
        :...,
        %{"type" => "message_completed", "role" => "assistant"},
        :...,
        "turn_completed"
      ])

      assert Events.check_grammar(log) == []

      turn_id = Enum.find(log, &(&1["type"] == "turn_started"))["turn_id"]
      assert is_integer(turn_id)

      assert Enum.find(log, &(&1["type"] == "turn_completed"))
             |> Map.take(["turn_id", "stop_reason", "v"]) == %{
               "turn_id" => turn_id,
               "stop_reason" => "end_turn",
               "v" => 1
             }
    end

    test "a failing responder ends in turn_error", %{conv: conv, events: events} do
      {:ok, pid} =
        Machine.start_link(
          conversation_id: conv.id,
          llm_responder: fn _p, _c -> {:error, "provider down"} end
        )

      assert {:error, _} = Machine.submit(pid, "hi", timeout: 3_000)

      log = Events.await_sequence(events, ["turn_error"])
      assert %{"error" => error} = List.last(log)
      assert error =~ "provider down"
      assert Events.check_grammar(log) == []
    end

    test "a cancelled turn ends in turn_cancelled, once", %{conv: conv, events: events} do
      {:ok, pid} =
        Machine.start_link(
          conversation_id: conv.id,
          llm_responder: Faults.blocking_responder(self(), "x")
        )

      task = Task.async(fn -> Machine.submit(pid, "hi", timeout: 3_000) end)
      assert_receive {:responder_started, responder}, 5_000
      on_exit(fn -> if Process.alive?(responder), do: send(responder, :release) end)
      Machine.cancel(pid)
      Task.await(task)

      log = Events.await_sequence(events, ["turn_cancelled"])
      Wait.await_state(pid, :idle)

      # The grammar allows one terminal event per turn, so it also rules out a completed or
      # failed event after the cancel. The log is read after the machine is idle.
      assert Events.check_grammar(events) == []

      assert Events.types(events)
             |> Enum.filter(&(&1 in ~w(turn_cancelled turn_completed turn_error))) ==
               ["turn_cancelled"]

      assert List.last(log)["type"] == "turn_cancelled"
    end

    test "a tool call publishes started and completed with the same tool call id", %{
      conv: conv,
      events: events
    } do
      {:ok, pid} =
        Machine.start_link(
          conversation_id: conv.id,
          llm_responder: Faults.tool_then_text_responder("read", %{"path" => "x"}, "done"),
          tool_executor: fn _n, _a, _c -> %{"output" => "ok"} end
        )

      {:ok, _} = Machine.submit(pid, "go", timeout: 3_000)
      log = Events.await_sequence(events, ["turn_completed"])
      started = Enum.find(log, &(&1["type"] == "tool_started"))
      completed = Enum.find(log, &(&1["type"] == "tool_completed"))
      assert started["tool_call_id"] == completed["tool_call_id"]
      assert started["turn_id"] == completed["turn_id"]
      assert Events.check_grammar(log) == []
    end

    test "a settings change publishes mode_changed, and a todo publishes plan_updated", %{
      conv: conv,
      events: events
    } do
      Storage.configure_agent!(conv.id, %{"executionMode" => "plan", "maxExecutionMode" => "plan"})

      Events.assert_sequence(events, [
        %{"type" => "mode_changed", "mode" => "plan", "max_mode" => "plan"}
      ])

      SuperPi.Plugins.Todo.wrap_tool(
        "todo",
        %{"action" => "add", "text" => "a"},
        fn _ -> %{} end,
        %{conversation_id: conv.id}
      )

      Events.assert_sequence(events, [
        "mode_changed",
        :...,
        %{
          "type" => "plan_updated",
          "entries" => &match?([%{"text" => "a", "completed" => false}], &1)
        }
      ])
    end
  end

  describe "OpenAI renderer (the Gateway's SSE output)" do
    @state [id: "chatcmpl-1", created: 100, model: "m"]

    defp ev(map), do: Event.from_wire(map)

    test "text and thinking deltas are the chunks that the Gateway always sent" do
      chunks =
        Renderer.render_all(
          Renderer.OpenAI,
          [
            ev(%{"type" => "text_delta", "delta" => "A"}),
            ev(%{"type" => "thinking_delta", "delta" => "B"})
          ],
          @state
        )

      assert Enum.map(chunks, &Jason.encode!/1) == [
               ~s({"choices":[{"delta":{"content":"A"},"finish_reason":null,"index":0}],"created":100,"id":"chatcmpl-1","model":"m","object":"chat.completion.chunk"}),
               ~s({"choices":[{"delta":{"reasoning_content":"B"},"finish_reason":null,"index":0}],"created":100,"id":"chatcmpl-1","model":"m","object":"chat.completion.chunk"})
             ]
    end

    test "tool progress goes to reasoning_content with the argument preview" do
      [started, done] =
        Renderer.render_all(
          Renderer.OpenAI,
          [
            ev(%{
              "type" => "tool_started",
              "name" => "bash",
              "arguments" => %{"command" => "ls"}
            }),
            ev(%{
              "type" => "tool_completed",
              "name" => "bash",
              "is_error" => false,
              "output" => "a\nb"
            })
          ],
          @state
        )

      assert get_in(started, ["choices", Access.at(0), "delta", "reasoning_content"]) ==
               "⚙️ Executing bash: $ ls\n"

      assert get_in(done, ["choices", Access.at(0), "delta", "reasoning_content"]) ==
               "✅ bash completed -> a\nb\n\n"
    end

    test "long output is cut at 80 characters and other events render nothing" do
      long = String.duplicate("x", 200)

      [done] =
        Renderer.render_all(
          Renderer.OpenAI,
          [
            ev(%{"type" => "tool_completed", "name" => "t", "is_error" => true, "output" => long})
          ],
          @state
        )

      text = get_in(done, ["choices", Access.at(0), "delta", "reasoning_content"])
      assert text == "❌ t completed -> " <> String.duplicate("x", 81) <> "...\n\n"

      assert [] =
               Renderer.render_all(
                 Renderer.OpenAI,
                 [
                   ev(%{"type" => "state_changed", "status" => "idle"}),
                   ev(%{"type" => "turn_completed"})
                 ],
                 @state
               )
    end

    test "role, finish and usage chunks" do
      st = Renderer.OpenAI.init(@state)

      assert %{
               "choices" => [
                 %{"delta" => %{"role" => "assistant"}, "finish_reason" => nil, "index" => 0}
               ]
             } = Renderer.OpenAI.role_chunk(st)

      assert %{"choices" => [%{"delta" => %{}, "finish_reason" => "stop"}]} =
               Renderer.OpenAI.finish_chunk(st, "stop")

      assert %{"choices" => [], "usage" => %{"total_tokens" => 3}} =
               Renderer.OpenAI.usage_chunk(st, %{"total_tokens" => 3})
    end

    property "a text delta round-trips any UTF-8 string through the chunk" do
      check all(text <- string(:printable)) do
        [chunk] =
          Renderer.render_all(Renderer.OpenAI, [Event.text_delta(1, nil, 0, text)], @state)

        assert chunk
               |> Jason.encode!()
               |> Jason.decode!()
               |> get_in(["choices", Access.at(0), "delta", "content"]) == text
      end
    end
  end

  describe "RPC and TUI renderers" do
    test "RPC is the identity on the wire map" do
      event = Event.tool_started(1, 2, "c", "n", %{"a" => 1})
      assert [Event.to_wire(event)] == Renderer.render_all(Renderer.RPC, [event])
    end

    test "TUI tags its output" do
      out =
        Renderer.render_all(Renderer.TUI, [
          Event.text_delta(1, 1, 0, "hi"),
          Event.tool_started(1, 1, "c", "bash", %{}),
          Event.ui_request(1, "r", %{"kind" => "questionnaire", "questions" => []}),
          Event.permission_request(1, 1, %{"request_id" => "p"}),
          Event.turn_completed(1, 1, %{}, 0),
          Event.turn_cancelled(1, 1, 0),
          Event.turn_error(1, 1, "bad", 0),
          Event.state_changed(1, 1, "idle")
        ])

      assert [
               {:text, "hi"},
               {:line, "[tool] bash"},
               {:ask, %{"request_id" => "r"}},
               {:permission, %{"request_id" => "p"}},
               {:done, :ok},
               {:done, :cancelled},
               {:done, {:error, "bad"}}
             ] = out
    end
  end

  describe "subscriptions (R9, T29)" do
    alias SuperPi.Event.{Replay, Subscription}
    alias SuperPi.RPC.Server, as: RPC

    defp new_conv, do: 1_000_000 + System.unique_integer([:positive])
    defp publish_text(conv, delta), do: Event.publish(Event.text_delta(conv, 1, 0, delta))

    defp subscription_pid(conv), do: Process.get({:event_subscription, conv})

    defp stats(conv), do: GenServer.call(subscription_pid(conv), :stats)

    defp receive_text(conv, acc \\ "") do
      receive do
        {:conversation_event, ^conv, %{"type" => "text_delta", "delta" => d}} ->
          receive_text(conv, acc <> d)
      after
        1_000 -> acc
      end
    end

    test "an event arrives once, in order, and none arrives after unsubscribe" do
      conv = new_conv()
      :ok = Event.subscribe(conv)
      for n <- 1..50, do: Event.publish(Event.text_delta(conv, 1, n, "x"))

      for n <- 1..50 do
        assert_receive {:conversation_event, ^conv, %{"index" => ^n}}, 1_000
      end

      refute_receive {:conversation_event, ^conv, _}, 50

      :ok = Event.unsubscribe(conv)
      publish_text(conv, "late")
      refute_receive {:conversation_event, ^conv, _}, 50
      assert Subscription.count(conv) == 0
    end

    test "a second subscribe replaces the first, so an event is not delivered twice" do
      conv = new_conv()
      :ok = Event.subscribe(conv)
      :ok = Event.subscribe(conv)
      publish_text(conv, "once")
      assert_receive {:conversation_event, ^conv, %{"delta" => "once"}}, 1_000
      refute_receive {:conversation_event, ^conv, _}, 50
      assert Subscription.count(conv) == 1
      Event.unsubscribe(conv)
    end

    test "a subscription stops when its consumer exits" do
      conv = new_conv()
      parent = self()

      consumer =
        spawn(fn ->
          Event.subscribe(conv)
          send(parent, {:subscribed, Process.get({:event_subscription, conv})})

          receive do
            :stop -> :ok
          end
        end)

      assert_receive {:subscribed, sub}, 1_000
      ref = Process.monitor(sub)
      send(consumer, :stop)
      assert_receive {:DOWN, ^ref, :process, ^sub, _}, 1_000
    end

    test "a consumer that never reads keeps a bounded mailbox and a bounded buffer" do
      conv = new_conv()
      :ok = Event.subscribe(conv)
      window = SuperPi.Config.get(:event_consumer_window, 100)
      max = SuperPi.Config.get(:event_buffer_max, 1_000)

      # Each event is 600 bytes of text, so 20_000 of them are 12 MB if kept.
      chunk = String.duplicate("x", 600)
      for _ <- 1..20_000, do: publish_text(conv, chunk)

      # The call is answered after the 20_000 events that are in the subscription's mailbox.
      assert %{buffered: buffered} = stats(conv)
      {:message_queue_len, in_mailbox} = Process.info(self(), :message_queue_len)

      assert in_mailbox <= window
      assert buffered <= max
      :erlang.garbage_collect(subscription_pid(conv))
      {:memory, bytes} = Process.info(subscription_pid(conv), :memory)
      assert bytes < 4_000_000
      Event.unsubscribe(conv)
    end

    test "when the consumer catches up it gets all the text of consecutive deltas" do
      conv = new_conv()
      :ok = Event.subscribe(conv)
      parts = for n <- 1..3_000, do: "<#{n}>"
      for p <- parts, do: publish_text(conv, p)
      assert stats(conv).dropped == 0

      assert receive_text(conv) == Enum.join(parts)
      Event.unsubscribe(conv)
    end

    test "positions: true puts the replay position in the wire map" do
      conv = new_conv()
      :ok = Event.subscribe(conv, positions: true)
      publish_text(conv, "a")
      publish_text(conv, "b")
      assert_receive {:conversation_event, ^conv, %{"delta" => "a", "stream_seq" => 1}}, 1_000
      assert_receive {:conversation_event, ^conv, %{"delta" => "b", "stream_seq" => 2}}, 1_000
      Event.unsubscribe(conv)
    end

    test "the replay ring numbers events and keeps the newest ones" do
      conv = new_conv()
      for n <- 1..300, do: Event.publish(Event.text_delta(conv, 1, n, "x"))

      assert Replay.head(conv) == 300
      %{events: events, gap: gap} = Replay.since(conv, 290)
      assert Enum.map(events, &elem(&1, 0)) == Enum.to_list(291..300)
      refute gap

      # The ring keeps 256, so position 10 is gone.
      %{events: old, gap: true} = Replay.since(conv, 10)
      assert length(old) == 256
      assert elem(hd(old), 0) == 45

      # A position above the head means the counter restarted (the machine moved).
      assert %{gap: true} = Replay.since(conv, 5_000)
    end

    test "a conversation that publishes nothing loses its ring" do
      conv = new_conv()
      publish_text(conv, "x")
      assert Replay.head(conv) == 1

      Application.put_env(:super_pi, :event_replay_ttl_ms, -1)
      on_exit(fn -> Application.delete_env(:super_pi, :event_replay_ttl_ms) end)
      send(Replay, :sweep)
      _ = :sys.get_state(Replay)

      assert Replay.head(conv) == 0
      assert %{events: []} = Replay.since(conv, 0)
    end

    defp watch(state, params) do
      raw =
        Jason.encode!(%{
          "jsonrpc" => "2.0",
          "id" => 1,
          "method" => "session.watch",
          "params" => params
        })

      RPC.handle_rpc_payload(raw, state)
    end

    defp queued_types(state, notifs) do
      sent = for %{"params" => %{"events" => evs}} <- notifs, ev <- evs, do: ev
      Enum.map(sent ++ state.coalesced_queue, & &1["type"])
    end

    test "session.watch with after_seq replays what the ring holds after that position" do
      conv = new_conv()
      Event.publish(Event.turn_started(conv, 1, 5))
      Event.publish(Event.text_delta(conv, 1, 0, "a"))
      Event.publish(Event.turn_completed(conv, 1, %{}, 6))

      {reply, state, notifs} =
        watch(RPC.new_client_state(), %{"conversation_id" => conv, "after_seq" => 1})

      assert %{"result" => %{"stream_seq" => 3} = result} = reply
      refute Map.has_key?(result, "replay_gap")
      assert queued_types(state, notifs) == ["watch_started", "text_delta", "turn_completed"]

      # The envelope names the position of the newest event, the payload is unchanged.
      assert Enum.all?(notifs, &(&1["params"]["stream_seq"] in [nil, 2, 3]))
      replayed = for %{"params" => %{"events" => evs}} <- notifs, ev <- evs, do: ev
      refute Enum.any?(replayed, &Map.has_key?(&1, "stream_seq"))
      Event.unsubscribe(conv)
    end

    test "session.watch without after_seq replays nothing, and a stale position reports a gap" do
      conv = new_conv()
      publish_text(conv, "a")

      {reply, state, notifs} = watch(RPC.new_client_state(), %{"conversation_id" => conv})
      assert %{"result" => %{"stream_seq" => 1}} = reply
      assert queued_types(state, notifs) == ["watch_started"]
      Event.unsubscribe(conv)

      {reply, _, _} =
        watch(RPC.new_client_state(), %{"conversation_id" => conv, "after_seq" => 99})

      assert %{"result" => %{"replay_gap" => true}} = reply
      Event.unsubscribe(conv)
    end

    test "session.watch rejects an after_seq that is not a non-negative integer" do
      for bad <- [-1, "3", 1.5] do
        {reply, _, _} =
          watch(RPC.new_client_state(), %{"conversation_id" => 1, "after_seq" => bad})

        assert %{"error" => %{"code" => -32602}} = reply
      end
    end
  end
end
