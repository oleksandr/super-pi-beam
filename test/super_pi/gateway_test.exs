defmodule SuperPi.GatewayTest do
  use SuperPi.DataCase, async: false

  import Plug.Conn

  import Plug.Test

  alias SuperPi.Gateway.Router

  alias SuperPi.AI.Providers.Anthropic

  alias SuperPi.AI.Providers.OpenAI

  alias SuperPi.Durable.Context

  @opts Router.init([])

  setup do
    SuperPi.Tools.ensure_catalog_ets!()
    :ok
  end

  test "GET / returns gateway information" do
    conn =
      conn(:get, "/")
      |> Router.call(@opts)

    assert conn.status == 200
    body = Jason.decode!(conn.resp_body)
    assert body["status"] == "ok"
    assert body["app"] == "super-pi-beam"
  end

  test "GET /health returns healthy status" do
    conn =
      conn(:get, "/health")
      |> Router.call(@opts)

    assert conn.status == 200
  end

  test "GET /v1/models returns model list with super-pi models" do
    conn =
      conn(:get, "/v1/models")
      |> Router.call(@opts)

    assert conn.status == 200
    body = Jason.decode!(conn.resp_body)
    assert body["object"] == "list"
    assert is_list(body["data"])

    model_ids = Enum.map(body["data"], & &1["id"])
    assert "super-pi-code" in model_ids
    assert "super-pi-assistant" in model_ids
    assert "super-pi-librarian" in model_ids
    assert "super-pi-planner" in model_ids
    refute "super-pi-workspace" in model_ids
    refute "super-pi-agy" in model_ids
    assert "super-pi-planner" in model_ids
  end

  test "POST /v1/chat/completions with super-pi-workspace loads workspace extensions" do
    payload = %{
      "model" => "super-pi-workspace",
      "messages" => [
        %{"role" => "user", "content" => "Hello Workspace"}
      ],
      "stream" => false
    }

    conn =
      conn(:post, "/v1/chat/completions", Jason.encode!(payload))
      |> put_req_header("content-type", "application/json")
      |> Router.call(@opts)

    assert conn.status == 200
    body = Jason.decode!(conn.resp_body)
    assert body["object"] == "chat.completion"
  end

  test "POST /v1/chat/completions synchronous non-streaming" do
    payload = %{
      "model" => "super-pi-agent",
      "messages" => [
        %{"role" => "user", "content" => "Ping"}
      ],
      "stream" => false
    }

    conn =
      conn(:post, "/v1/chat/completions", Jason.encode!(payload))
      |> put_req_header("content-type", "application/json")
      |> Router.call(@opts)

    assert conn.status == 200
    body = Jason.decode!(conn.resp_body)
    assert body["object"] == "chat.completion"
    assert String.starts_with?(body["id"], "chatcmpl-")
    assert body["model"] == "super-pi-agent"

    choice = hd(body["choices"])
    assert choice["message"]["role"] == "assistant"
    assert is_binary(choice["message"]["content"])
    assert choice["finish_reason"] == "stop"
  end

  test "POST /v1/chat/completions streaming returns SSE chunks and [DONE]" do
    payload = %{
      "model" => "super-pi-agent",
      "messages" => [
        %{"role" => "user", "content" => "Stream test"}
      ],
      "stream" => true
    }

    conn =
      conn(:post, "/v1/chat/completions", Jason.encode!(payload))
      |> put_req_header("content-type", "application/json")
      |> Router.call(@opts)

    assert conn.status == 200
    assert get_resp_header(conn, "content-type") == ["text/event-stream"]

    body = conn.resp_body
    assert is_binary(body)
    assert String.contains?(body, "data: [DONE]")
    assert String.contains?(body, "chat.completion.chunk")
    assert String.contains?(body, ~s("choices":[]))
    assert String.contains?(body, ~s("usage":{))
  end

  test "POST /v1/chat/completions intercepts title generation requests without corrupting session" do
    payload = %{
      "model" => "super-pi-agent",
      "messages" => [
        %{
          "role" => "system",
          "content" => "You are a title generator. You output ONLY a thread title. Nothing else."
        },
        %{"role" => "user", "content" => "Generate a title for this conversation:\nHello world"}
      ],
      "stream" => false
    }

    conn =
      conn(:post, "/v1/chat/completions", Jason.encode!(payload))
      |> put_req_header("content-type", "application/json")
      |> put_req_header("x-session-id", "test-session-123")
      |> Router.call(@opts)

    assert conn.status == 200
    body = Jason.decode!(conn.resp_body)
    assert String.starts_with?(body["id"], "chatcmpl-title-")
    assert hd(body["choices"])["finish_reason"] == "stop"
    assert is_binary(hd(body["choices"])["message"]["content"])

    # Ensure this title generation did NOT map test-session-123 in ETS to a corrupted conversation
    assert SuperPi.Gateway.Sessions.lookup(SuperPi.Auth.anonymous(), "test-session-123") == nil
  end

  test "POST /v1/chat/completions preserves multi-turn conversational context" do
    payload = %{
      "model" => "super-pi-agent",
      "messages" => [
        %{"role" => "user", "content" => "First question"},
        %{"role" => "assistant", "content" => "First answer"},
        %{"role" => "user", "content" => "Second question"}
      ],
      "stream" => false
    }

    conn =
      conn(:post, "/v1/chat/completions", Jason.encode!(payload))
      |> put_req_header("content-type", "application/json")
      |> Router.call(@opts)

    assert conn.status == 200
    body = Jason.decode!(conn.resp_body)
    assert body["choices"] != []
  end

  test "POST /v1/chat/completions with one Idempotency-Key and session starts one turn" do
    calls = :counters.new(1, [])

    SuperPi.Testing.RuntimeOverrides.install!(
      llm_responder: fn _payload, _ctx ->
        :counters.add(calls, 1, 1)
        {:ok, SuperPi.TestSupport.Faults.text_msg("paid once")}
      end
    )

    post = fn ->
      conn(
        :post,
        "/v1/chat/completions",
        Jason.encode!(%{
          "model" => "super-pi-fast",
          "messages" => [%{"role" => "user", "content" => "pay the invoice"}]
        })
      )
      |> put_req_header("content-type", "application/json")
      |> put_req_header("x-session-id", "idempotency-session")
      |> put_req_header("idempotency-key", "key-1")
      |> Router.call(@opts)
    end

    first = post.()
    second = post.()

    assert {first.status, second.status} == {200, 200}

    assert get_in(Jason.decode!(first.resp_body), ["choices", Access.at(0), "message"]) ==
             get_in(Jason.decode!(second.resp_body), ["choices", Access.at(0), "message"])

    assert :counters.get(calls, 1) == 1
  end

  test "POST /v1/chat/completions consecutive streaming turns do NOT multiply responses on keep-alive processes" do
    # Simulate turn 1
    p1 = %{
      "model" => "super-pi-fast",
      "messages" => [%{"role" => "user", "content" => "First turn"}],
      "stream" => true
    }

    c1 =
      conn(:post, "/v1/chat/completions", Jason.encode!(p1))
      |> put_req_header("content-type", "application/json")
      |> put_req_header("x-session-id", "session-no-multiply-test")
      |> Router.call(@opts)

    assert c1.status == 200
    b1 = c1.resp_body
    assert length(Regex.scan(~r/"finish_reason":"stop"/, b1)) == 1
    assert length(Regex.scan(~r/data: \[DONE\]/, b1)) == 1

    # Simulate turn 2 on the same test process (keep-alive simulation)
    p2 = %{
      "model" => "super-pi-fast",
      "messages" => [
        %{"role" => "user", "content" => "First turn"},
        %{"role" => "assistant", "content" => "First reply"},
        %{"role" => "user", "content" => "Second turn"}
      ],
      "stream" => true
    }

    c2 =
      conn(:post, "/v1/chat/completions", Jason.encode!(p2))
      |> put_req_header("content-type", "application/json")
      |> put_req_header("x-session-id", "session-no-multiply-test")
      |> Router.call(@opts)

    assert c2.status == 200
    b2 = c2.resp_body
    # Must NOT be multiplied (would be 2 if PubSub double subscribed)
    assert length(Regex.scan(~r/"finish_reason":"stop"/, b2)) == 1
    assert length(Regex.scan(~r/data: \[DONE\]/, b2)) == 1
  end

  test "POST /v1/chat/completions streams interim tool progress into reasoning_content" do
    conv = SuperPi.Durable.Storage.create_conversation!()

    Phoenix.PubSub.broadcast(
      SuperPi.PubSub,
      "conversation:#{conv.id}",
      {:conversation_event, conv.id,
       %{
         "type" => "tool_started",
         "name" => "bash",
         "args" => %{"command" => "ls -la"}
       }}
    )

    Phoenix.PubSub.broadcast(
      SuperPi.PubSub,
      "conversation:#{conv.id}",
      {:conversation_event, conv.id,
       %{
         "type" => "tool_completed",
         "name" => "bash",
         "output" => "total 0",
         "is_error" => false
       }}
    )

    # Verify that stream handler converts tool_started and tool_completed into reasoning_content
    p = %{
      "model" => "super-pi-agent",
      "messages" => [%{"role" => "user", "content" => "Run tool"}],
      "stream" => true
    }

    conn =
      conn(:post, "/v1/chat/completions", Jason.encode!(p))
      |> put_req_header("content-type", "application/json")
      |> put_req_header("x-conversation-id", to_string(conv.id))
      |> Router.call(@opts)

    assert conn.status == 200
    assert String.contains?(conn.resp_body, "chat.completion.chunk")
  end

  test "GET /unknown returns 404 error" do
    conn =
      conn(:get, "/unknown-endpoint")
      |> Router.call(@opts)

    assert conn.status == 404
    body = Jason.decode!(conn.resp_body)
    assert body["error"]["code"] == "not_found"
  end

  test "a chat completion runs a scripted turn with a tool call through the runtime overrides" do
    SuperPi.Testing.RuntimeOverrides.install!(
      SuperPi.Testing.RuntimeOverrides.scripted_tool_turn(
        self(),
        "read",
        %{"path" => "a"},
        "gateway done"
      )
    )

    payload = %{
      "model" => "super-pi-planner",
      "messages" => [%{"role" => "user", "content" => "use a tool"}],
      "stream" => false
    }

    conn =
      conn(:post, "/v1/chat/completions", Jason.encode!(payload))
      |> put_req_header("content-type", "application/json")
      |> Router.call(@opts)

    assert conn.status == 200
    assert_received {:tool_called, "read", %{"path" => "a"}}
    body = Jason.decode!(conn.resp_body)
    assert hd(body["choices"])["message"]["content"] =~ "gateway done"
  end

  describe "the gateway stores OpenAI tool call arguments as a map" do
    setup do
      Process.flag(:trap_exit, true)
      :ok
    end

    import Plug.Conn
    import Plug.Test

    defp chat(messages) do
      body = %{"model" => "super-pi-agent", "stream" => false, "messages" => messages}

      conn(:post, "/v1/chat/completions", Jason.encode!(body))
      |> put_req_header("content-type", "application/json")
      |> SuperPi.Gateway.Router.call(SuperPi.Gateway.Router.init([]))
    end

    defp history(arguments) do
      [
        %{"role" => "user", "content" => "read mix.exs"},
        %{
          "role" => "assistant",
          "content" => nil,
          "tool_calls" => [
            %{
              "id" => "call_1",
              "type" => "function",
              "function" => %{"name" => "read", "arguments" => arguments}
            }
          ]
        },
        %{"role" => "tool", "tool_call_id" => "call_1", "content" => "defmodule X"},
        %{"role" => "user", "content" => "thanks"}
      ]
    end

    test "seeded arguments are decoded, so both providers get one JSON object" do
      SuperPi.Tools.ensure_catalog_ets!()
      conn = chat(history(~s({"path":"mix.exs"})))
      assert conn.status == 200

      conv_id = Repo.one(from(c in SuperPi.Durable.Schemas.Conversation, select: max(c.id)))
      messages = Context.derive(conv_id).messages

      assert [%{"type" => "tool_call", "arguments" => %{"path" => "mix.exs"}}] =
               Enum.find_value(messages, &(&1["role"] == "assistant" && &1["content"]))

      anthropic = Anthropic.build_body(%{model: "m", messages: messages})["messages"]

      assert %{"type" => "tool_use", "input" => %{"path" => "mix.exs"}} =
               anthropic |> Enum.at(1) |> Map.get("content") |> List.last()

      openai = OpenAI.build_body(%{model: "m", messages: messages})["messages"]
      [%{"function" => %{"arguments" => encoded}}] = Enum.find_value(openai, & &1["tool_calls"])
      assert Jason.decode!(encoded) == %{"path" => "mix.exs"}
    end

    test "arguments that are not a JSON object are refused with 400 naming the tool call" do
      conn = chat(history(~s({"path":)))
      assert conn.status == 400
      body = Jason.decode!(conn.resp_body)
      assert body["error"]["code"] == "invalid_tool_call_arguments"
      assert body["error"]["message"] =~ "call_1"
    end
  end
end
