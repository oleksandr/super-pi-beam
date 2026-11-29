defmodule SuperPi.Gateway.AGUIEndpointsTest do
  @moduledoc """
  The three routes of `SuperPi.Gateway.AGUI` under `/agui/v1`, called through the router:
  `POST /run`, `GET /sessions/:id/events` and `POST /sessions/:id/input`. The event renderer and
  the permission round trip are in `test/super_pi/agui_test.exs`.
  """
  use SuperPi.DataCase, async: false

  import Plug.Conn
  import Plug.Test

  alias SuperPi.Durable.Storage
  alias SuperPi.Event
  alias SuperPi.Gateway.{Router, Sessions}
  alias SuperPi.UI.Broker

  @opts Router.init([])

  setup do
    SuperPi.Tools.ensure_catalog_ets!()
    :ok
  end

  defmodule SinkAdapter do
    @moduledoc false
    # A Plug.Test adapter that forwards each chunk to the process in `:chunk_sink` of the
    # process dictionary, so a test reads an SSE stream while the request still runs.
    alias Plug.Adapters.Test.Conn, as: T

    defdelegate send_resp(s, st, h, b), to: T
    defdelegate send_file(s, st, h, f, o, l), to: T
    defdelegate send_chunked(s, st, h), to: T
    defdelegate read_req_body(s, o), to: T
    defdelegate inform(s, st, h), to: T
    defdelegate upgrade(s, p, o), to: T
    defdelegate push(s, p, h), to: T
    defdelegate get_peer_data(s), to: T
    defdelegate get_http_protocol(s), to: T

    def chunk(state, data) do
      send(Process.get(:chunk_sink), {:chunk, IO.iodata_to_binary(data)})
      {:ok, "", state}
    end
  end

  defmodule ClosedAdapter do
    @moduledoc false
    alias Plug.Adapters.Test.Conn, as: T

    defdelegate send_resp(s, st, h, b), to: T
    defdelegate send_file(s, st, h, f, o, l), to: T
    defdelegate send_chunked(s, st, h), to: T
    defdelegate read_req_body(s, o), to: T
    defdelegate inform(s, st, h), to: T
    defdelegate upgrade(s, p, o), to: T
    defdelegate push(s, p, h), to: T
    defdelegate get_peer_data(s), to: T
    defdelegate get_http_protocol(s), to: T
    def chunk(_state, _data), do: {:error, :closed}
  end

  defp with_adapter(conn, module) do
    {_old, state} = conn.adapter
    %{conn | adapter: {module, state}}
  end

  defp post(path, body, headers \\ []) do
    conn(:post, path, Jason.encode!(body))
    |> put_req_header("content-type", "application/json")
    |> then(fn c -> Enum.reduce(headers, c, fn {k, v}, acc -> put_req_header(acc, k, v) end) end)
    |> Router.call(@opts)
  end

  defp events(body) do
    body
    |> String.split("\n\n", trim: true)
    |> Enum.filter(&String.starts_with?(&1, "data: "))
    |> Enum.map(fn "data: " <> json -> Jason.decode!(json) end)
  end

  defp types(body), do: body |> events() |> Enum.map(& &1["type"])

  defp run(thread, content, extra \\ %{}, path \\ "/agui/v1/run") do
    post(
      path,
      Map.merge(
        %{"threadId" => thread, "messages" => [%{"role" => "user", "content" => content}]},
        extra
      )
    )
  end

  # A conversation with an agent document, as the other routes require.
  defp conversation, do: Storage.create_conversation!(agent: %{"model" => "super-pi-fast"})

  describe "POST /run: request" do
    test "needs a threadId" do
      for body <- [%{"messages" => []}, %{"threadId" => "", "messages" => []}, %{"threadId" => 5}] do
        conn = post("/agui/v1/run", body)
        assert conn.status == 400

        assert %{"error" => %{"message" => "`threadId` is required"}} =
                 Jason.decode!(conn.resp_body)
      end
    end

    test "needs messages with a user message that has text" do
      conn = post("/agui/v1/run", %{"threadId" => "t"})
      assert conn.status == 400
      assert Jason.decode!(conn.resp_body)["error"]["message"] =~ "`messages` is required"

      for messages <- [
            [],
            [%{"role" => "assistant", "content" => "hi"}],
            [%{"role" => "user", "content" => ""}],
            ["text"]
          ] do
        conn = post("/agui/v1/run", %{"threadId" => "t", "messages" => messages})
        assert conn.status == 400, inspect(messages)
        assert Jason.decode!(conn.resp_body)["error"]["message"] =~ "needs a user message"
      end
    end

    test "an unknown harness is a 400 that names it" do
      conn = run("t-bad-harness", "hi", %{"forwardedProps" => %{"harness" => "nope"}})
      assert conn.status == 400
      assert Jason.decode!(conn.resp_body)["error"]["message"] == "Unknown harness: nope"
    end

    test "the harness may come from a header" do
      conn =
        post(
          "/agui/v1/run",
          %{"threadId" => "t-hdr", "messages" => [%{"role" => "user", "content" => "hi"}]},
          [{"x-super-pi-harness", "nope"}]
        )

      assert conn.status == 400
      assert Jason.decode!(conn.resp_body)["error"]["message"] == "Unknown harness: nope"
    end

    test "a refused request creates no conversation and no session mapping" do
      principal = SuperPi.Auth.anonymous()
      post("/agui/v1/run", %{"threadId" => "t-refused", "messages" => []})

      assert {_id, true} =
               Sessions.fetch_or_create(principal, "agui:t-refused", fn ->
                 Storage.create_conversation!()
               end)
    end
  end

  describe "POST /run: stream" do
    test "answers with an event stream that opens with a snapshot and ends with the run" do
      conn = run("t-stream", "hello")
      assert conn.status == 200
      assert ["text/event-stream" <> _] = get_resp_header(conn, "content-type")

      kinds = types(conn.resp_body)
      assert hd(kinds) == "STATE_SNAPSHOT"
      assert "RUN_STARTED" in kinds
      assert List.last(kinds) in ["RUN_FINISHED", "RUN_ERROR"]
    end

    test "the same threadId keeps one conversation, a new one starts another" do
      principal = SuperPi.Auth.anonymous()

      run("t-same", "one")
      {first, false} = Sessions.fetch_or_create(principal, "agui:t-same", fn -> flunk("new") end)
      run("t-same", "two")
      {second, false} = Sessions.fetch_or_create(principal, "agui:t-same", fn -> flunk("new") end)
      run("t-other", "three")
      {other, false} = Sessions.fetch_or_create(principal, "agui:t-other", fn -> flunk("new") end)

      assert first == second
      assert other != first
    end

    test "text parts in the content are joined into the prompt" do
      content = [
        %{"type" => "text", "text" => "part one "},
        %{"type" => "text", "text" => "two"},
        %{}
      ]

      conn = run("t-parts", content)
      assert conn.status == 200

      principal = SuperPi.Auth.anonymous()

      {conv_id, false} =
        Sessions.fetch_or_create(principal, "agui:t-parts", fn -> flunk("new") end)

      stored =
        Repo.all(
          from(e in SuperPi.Durable.Schemas.Entry,
            where: e.conversation_id == ^conv_id and e.kind == "pi.message"
          )
        )

      assert Enum.any?(stored, &(inspect(&1.data) =~ "part one two"))
    end

    test "earlier text messages of a new thread become its history" do
      messages = [
        %{"role" => "user", "content" => "earlier question"},
        %{"role" => "assistant", "content" => "earlier answer"},
        %{"role" => "tool", "content" => "ignored"},
        %{"role" => "user", "content" => ""},
        %{"role" => "user", "content" => "current question"}
      ]

      post("/agui/v1/run", %{"threadId" => "t-seed", "messages" => messages})

      principal = SuperPi.Auth.anonymous()

      {conv_id, false} =
        Sessions.fetch_or_create(principal, "agui:t-seed", fn -> flunk("new") end)

      texts =
        Repo.all(
          from(e in SuperPi.Durable.Schemas.Entry,
            where: e.conversation_id == ^conv_id and e.kind == "pi.message",
            order_by: e.seq
          )
        )
        |> Enum.map(&inspect(&1.data))

      assert Enum.any?(texts, &(&1 =~ "earlier question"))
      assert Enum.any?(texts, &(&1 =~ "earlier answer"))
      assert Enum.any?(texts, &(&1 =~ "current question"))
      refute Enum.any?(texts, &(&1 =~ "ignored"))
    end

    test "a stream that the client closed ends the request without a crash" do
      conn =
        conn(
          :post,
          "/agui/v1/run",
          Jason.encode!(%{
            "threadId" => "t-closed",
            "messages" => [%{"role" => "user", "content" => "hi"}]
          })
        )
        |> put_req_header("content-type", "application/json")
        |> with_adapter(ClosedAdapter)
        |> Router.call(@opts)

      assert conn.state == :chunked
    end

    test "the stream registers as a responder unless interactive=false" do
      run("t-interactive", "hi")
      principal = SuperPi.Auth.anonymous()

      {conv_id, false} =
        Sessions.fetch_or_create(principal, "agui:t-interactive", fn -> flunk("new") end)

      # The request ran in this process, which registered as the responder of the run.
      assert Broker.responder?(conv_id)

      run("t-quiet", "hi", %{}, "/agui/v1/run?interactive=false")

      {quiet_id, false} =
        Sessions.fetch_or_create(principal, "agui:t-quiet", fn -> flunk("new") end)

      refute Broker.responder?(quiet_id)
    end
  end

  describe "GET /sessions/:id/events" do
    test "an id that is not a number, or not a conversation, is a 404" do
      for id <- ["abc", "1.5", "99999999"] do
        conn = request(:get, "/agui/v1/sessions/#{id}/events")
        assert conn.status == 404, id

        assert %{"error" => %{"message" => "Conversation not found: " <> _}} =
                 Jason.decode!(conn.resp_body)
      end
    end

    test "sends both snapshots first, then each live event" do
      conv = conversation()

      Storage.append_entry!(conv.id, "pi.message", %{
        "role" => "user",
        "content" => [%{"type" => "text", "text" => "past"}]
      })

      parent = self()

      task =
        Task.async(fn ->
          Process.put(:chunk_sink, parent)

          conn(:get, "/agui/v1/sessions/#{conv.id}/events")
          |> with_adapter(SinkAdapter)
          |> Router.call(@opts)
        end)

      assert_receive {:chunk, first}, 5_000
      assert_receive {:chunk, second}, 5_000
      assert [%{"type" => "STATE_SNAPSHOT"}] = events(first)

      assert [%{"type" => "MESSAGES_SNAPSHOT", "messages" => [%{"role" => "user"} | _]}] =
               events(second)

      assert Broker.responder?(conv.id)

      Event.publish(Event.turn_started(conv.id, 1, 0))
      Event.publish(Event.text_delta(conv.id, 1, 0, "live text"))
      Event.publish(Event.turn_completed(conv.id, 1, %{}, 1))

      assert_receive {:chunk, live}, 5_000
      all = collect_chunks(live)
      assert Enum.any?(all, &(&1["type"] == "RUN_STARTED"))

      Task.shutdown(task, :brutal_kill)
    end

    test "a client that is gone ends the stream and leaves the topic" do
      conv = conversation()

      conn =
        conn(:get, "/agui/v1/sessions/#{conv.id}/events")
        |> with_adapter(ClosedAdapter)
        |> Router.call(@opts)

      assert conn.state == :chunked

      # The process left the topic, so a later event does not reach its mailbox.
      Event.publish(Event.turn_started(conv.id, 1, 0))
      refute_receive {:conversation_event, _, _}, 100
    end

    defp collect_chunks(first) do
      first_events = events(first)

      more =
        receive do
          {:chunk, next} -> collect_chunks(next)
        after
          200 -> []
        end

      first_events ++ more
    end
  end

  describe "POST /sessions/:id/input" do
    test "an id that is not a conversation is a 404" do
      for id <- ["abc", "99999999"] do
        assert post("/agui/v1/sessions/#{id}/input", %{"type" => "cancel"}).status == 404
      end
    end

    test "prompt is accepted, runs a turn and stores the text" do
      conv = conversation()
      Phoenix.PubSub.subscribe(SuperPi.PubSub, Event.topic(conv.id))

      conn =
        post("/agui/v1/sessions/#{conv.id}/input", %{"type" => "prompt", "text" => "from input"})

      assert conn.status == 202
      assert Jason.decode!(conn.resp_body) == %{"status" => "accepted"}

      assert_receive {:conversation_event, _, %{"type" => type}}
                     when type in ["turn_completed", "turn_error"],
                     10_000

      stored =
        Repo.all(
          from(e in SuperPi.Durable.Schemas.Entry,
            where: e.conversation_id == ^conv.id and e.kind == "pi.message"
          )
        )

      assert Enum.any?(stored, &(inspect(&1.data) =~ "from input"))
    end

    test "prompt with no text is a 400" do
      conv = conversation()

      for body <- [
            %{"type" => "prompt"},
            %{"type" => "prompt", "text" => ""},
            %{"type" => "prompt", "text" => 5}
          ] do
        conn = post("/agui/v1/sessions/#{conv.id}/input", body)
        assert conn.status == 400, inspect(body)
        assert Jason.decode!(conn.resp_body)["error"]["message"] =~ "Unknown input"
      end
    end

    test "an unknown type or a body without one is a 400" do
      conv = conversation()

      for body <- [%{"type" => "weird"}, %{}, %{"text" => "x"}] do
        assert post("/agui/v1/sessions/#{conv.id}/input", body).status == 400
      end
    end

    test "cancel answers 200 even when no turn runs" do
      conv = conversation()
      conn = post("/agui/v1/sessions/#{conv.id}/input", %{"type" => "cancel"})
      assert conn.status == 200
      assert Jason.decode!(conn.resp_body) == %{"status" => "cancelled"}
    end

    test "cancel ends a question that waits for an answer" do
      conv = conversation()
      register_responder(conv.id)
      asker = Task.async(fn -> Broker.ask(conv.id, %{"kind" => "questionnaire"}, 30_000) end)
      await_question(conv.id)

      assert post("/agui/v1/sessions/#{conv.id}/input", %{"type" => "cancel"}).status == 200
      assert {:error, :cancelled} = Task.await(asker, 5_000)
    end

    test "answer resolves a waiting question with the value" do
      conv = conversation()
      register_responder(conv.id)
      Phoenix.PubSub.subscribe(SuperPi.PubSub, Event.topic(conv.id))
      asker = Task.async(fn -> Broker.ask(conv.id, %{"kind" => "questionnaire"}, 30_000) end)

      assert_receive {:conversation_event, _, %{"type" => "ui_request", "request_id" => rid}},
                     5_000

      conn =
        post("/agui/v1/sessions/#{conv.id}/input", %{
          "type" => "answer",
          "request_id" => rid,
          "value" => %{"a" => 1}
        })

      assert conn.status == 200
      assert Jason.decode!(conn.resp_body) == %{"status" => "resolved"}
      assert {:ok, %{"a" => 1}} = Task.await(asker, 5_000)
    end

    test "permission accepts option_id and optionId" do
      conv = conversation()
      register_responder(conv.id)
      Phoenix.PubSub.subscribe(SuperPi.PubSub, Event.topic(conv.id))

      for key <- ["option_id", "optionId"] do
        asker = Task.async(fn -> Broker.ask(conv.id, %{"kind" => "questionnaire"}, 30_000) end)

        assert_receive {:conversation_event, _, %{"type" => "ui_request", "request_id" => rid}},
                       5_000

        body = %{"type" => "permission", "request_id" => rid, key => "allow_once"}
        assert post("/agui/v1/sessions/#{conv.id}/input", body).status == 200
        assert {:ok, "allow_once"} = Task.await(asker, 5_000)
      end
    end

    test "a request id of another conversation is a 404 and the question stays open" do
      mine = conversation()
      other = conversation()
      register_responder(mine.id)
      Phoenix.PubSub.subscribe(SuperPi.PubSub, Event.topic(mine.id))
      asker = Task.async(fn -> Broker.ask(mine.id, %{"kind" => "questionnaire"}, 30_000) end)

      assert_receive {:conversation_event, _, %{"type" => "ui_request", "request_id" => rid}},
                     5_000

      conn =
        post("/agui/v1/sessions/#{other.id}/input", %{
          "type" => "answer",
          "request_id" => rid,
          "value" => "x"
        })

      assert conn.status == 404
      assert Jason.decode!(conn.resp_body)["error"]["message"] =~ rid

      assert :ok = Broker.respond(rid, "late")
      assert {:ok, "late"} = Task.await(asker, 5_000)
    end

    test "a permission or answer without a request id is a 400" do
      conv = conversation()

      for type <- ["permission", "answer"] do
        assert post("/agui/v1/sessions/#{conv.id}/input", %{"type" => type}).status == 400
      end
    end

    defp register_responder(conv_id) do
      parent = self()

      pid =
        spawn(fn ->
          Broker.register_responder(conv_id)
          send(parent, :registered)
          SuperPi.Testing.Wait.hang()
        end)

      assert_receive :registered, 5_000
      on_exit(fn -> Process.exit(pid, :kill) end)
    end

    defp await_question(conv_id) do
      Phoenix.PubSub.subscribe(SuperPi.PubSub, Event.topic(conv_id))
      assert_receive {:conversation_event, _, %{"type" => "ui_request"}}, 5_000
    end
  end

  describe "unknown routes under /agui/v1" do
    test "answer 404 and name the path" do
      for {method, path} <- [
            {:get, "/agui/v1/nope"},
            {:post, "/agui/v1/run/extra"},
            {:get, "/agui/v1/run"}
          ] do
        conn = request(method, path)
        assert conn.status == 404, path
        assert %{"error" => %{"message" => message}} = Jason.decode!(conn.resp_body)
        assert message == "Endpoint not found: " <> path
      end
    end
  end

  defp request(method, path), do: conn(method, path) |> Router.call(@opts)
end
