defmodule SuperPi.Gateway.RouterEndpointsTest do
  @moduledoc """
  `SuperPi.Gateway.Router` by endpoint: what each route answers for the request shapes that the
  other router files do not send. Turn failures, SSE shape, seeding and ownership live in
  `router_test.exs`, `router_turns_test.exs` and `gateway_test.exs`.
  """
  use SuperPi.DataCase, async: false

  import Plug.Conn
  import Plug.Test

  alias SuperPi.Durable.Schemas.{Conversation, Entry}
  alias SuperPi.Durable.Storage
  alias SuperPi.Gateway.Router

  @opts Router.init([])

  setup do
    SuperPi.Tools.ensure_catalog_ets!()
    :ok
  end

  defp request(method, path, body \\ nil, headers \\ []) do
    conn =
      case body do
        nil -> conn(method, path)
        body when is_binary(body) -> conn(method, path, body)
        body -> conn(method, path, Jason.encode!(body))
      end

    conn = if body, do: put_req_header(conn, "content-type", "application/json"), else: conn

    headers
    |> Enum.reduce(conn, fn {k, v}, c -> put_req_header(c, k, v) end)
    |> Router.call(@opts)
  end

  defp chat(extra \\ %{}, headers \\ [], text \\ "ping") do
    body =
      Map.merge(
        %{
          "model" => "super-pi-code",
          "messages" => [%{"role" => "user", "content" => text}]
        },
        extra
      )

    request(:post, "/v1/chat/completions", body, headers)
  end

  defp json(conn), do: Jason.decode!(conn.resp_body)

  defp conversation_count, do: Repo.one(from(c in Conversation, select: count(c.id)))

  defp message_entries(conv_id) do
    Repo.all(
      from(e in Entry,
        where: e.conversation_id == ^conv_id and e.kind == "pi.message",
        order_by: e.seq
      )
    )
  end

  describe "GET /" do
    test "describes the gateway" do
      conn = request(:get, "/")
      assert conn.status == 200
      assert ["application/json" <> _] = get_resp_header(conn, "content-type")

      assert %{"status" => "ok", "app" => "super-pi-beam", "version" => _, "description" => _} =
               json(conn)
    end
  end

  describe "GET /health and GET /ready" do
    test "health is always healthy" do
      assert %{"status" => "healthy"} = request(:get, "/health") |> json()
    end

    test "ready is 200 while the node accepts work and 503 while it drains" do
      assert %{status: 200} = request(:get, "/ready")

      SuperPi.Drain.stop_accepting()
      on_exit(&SuperPi.Drain.resume/0)

      conn = request(:get, "/ready")
      assert conn.status == 503
      assert json(conn) == %{"status" => "shutting_down"}
    end
  end

  describe "GET /metrics" do
    test "answers in the Prometheus text format" do
      conn = request(:get, "/metrics")
      assert conn.status == 200
      assert ["text/plain; version=0.0.4" <> _] = get_resp_header(conn, "content-type")
      assert is_binary(conn.resp_body)
    end
  end

  describe "GET /cluster" do
    test "reports this node" do
      conn = request(:get, "/cluster")
      assert conn.status == 200
      body = json(conn)

      assert body["self"] == Atom.to_string(node())
      assert is_list(body["connected_nodes"])
      assert is_integer(body["machine_count"])
      assert is_boolean(body["accepting"])
      assert is_map(body["machines_per_node"])
    end
  end

  describe "GET /v1/models" do
    test "lists every harness as a model with its capabilities" do
      body = request(:get, "/v1/models") |> json()

      assert body["object"] == "list"
      harness_ids = Enum.map(SuperPi.Harness.list(), & &1.id())

      for harness <- SuperPi.Harness.list() do
        model = Enum.find(body["data"], &(&1["id"] == harness.id()))
        assert model["object"] == "model"
        assert model["owned_by"] == "super-pi"
        assert model["description"] == harness.description()
        assert is_map(model["capabilities"])
      end

      assert Enum.all?(harness_ids, &(&1 in Enum.map(body["data"], fn m -> m["id"] end)))
    end

    test "gives every model the fields of the OpenAI schema" do
      for model <- request(:get, "/v1/models") |> json() |> Map.fetch!("data") do
        assert %{"id" => _, "object" => "model", "created" => created, "owned_by" => _} = model
        assert is_integer(created)
      end
    end
  end

  describe "unknown routes" do
    test "answer 404 in the OpenAI error shape" do
      for {method, path} <- [
            {:get, "/nope"},
            {:post, "/v1/nope"},
            {:get, "/v1/chat/completions"},
            {:delete, "/v1/models"},
            {:put, "/health"}
          ] do
        conn = request(method, path)
        assert conn.status == 404, "#{method} #{path}"

        assert %{"error" => %{"type" => "invalid_request_error", "code" => "not_found"}} =
                 json(conn)
      end
    end

    test "name the path that was not found" do
      assert %{"error" => %{"message" => "Endpoint not found: /v1/embeddings"}} =
               request(:post, "/v1/embeddings", %{}) |> json()
    end
  end

  describe "POST /v1/chat/completions: request body" do
    test "a body that is not JSON is a 400 parse error" do
      conn = request(:post, "/v1/chat/completions", "{not json", [])
      conn = if conn.status, do: conn, else: flunk("no response")

      assert conn.status == 400

      assert %{"error" => %{"code" => "parse_error", "message" => "Bad Request: " <> _}} =
               json(conn)
    end

    test "a JSON body that is not an object is a 400" do
      conn = request(:post, "/v1/chat/completions", "[1,2]", [])
      assert conn.status == 400
      assert %{"error" => %{"message" => _}} = json(conn)
    end

    test "each missing field has its own message" do
      cases = [
        {%{"messages" => [%{"role" => "user", "content" => "x"}]}, "'model'"},
        {%{"model" => "", "messages" => []}, "'model'"},
        {%{"model" => 5, "messages" => []}, "'model'"},
        {%{"model" => "super-pi-code"}, "'messages'"},
        {%{"model" => "super-pi-code", "messages" => "x"}, "'messages'"},
        {%{"model" => "super-pi-code", "messages" => ["x"]}, "'messages'"}
      ]

      for {body, field} <- cases do
        conn = request(:post, "/v1/chat/completions", body)
        assert conn.status == 400, inspect(body)
        assert %{"error" => %{"code" => "invalid_params", "message" => msg}} = json(conn)
        assert msg =~ field
      end
    end

    test "a refused request creates no conversation" do
      before = conversation_count()
      assert request(:post, "/v1/chat/completions", %{"model" => "super-pi-code"}).status == 400
      assert conversation_count() == before
    end
  end

  describe "POST /v1/chat/completions: message content" do
    test "text parts are joined into the prompt" do
      content = [
        %{"type" => "text", "text" => "first part"},
        %{"type" => "image_url", "image_url" => %{"url" => "http://x/y.png"}},
        %{"text" => "second part"},
        "third part"
      ]

      conn =
        request(:post, "/v1/chat/completions", %{
          "model" => "super-pi-code",
          "messages" => [%{"role" => "user", "content" => content}]
        })

      assert conn.status == 200
      conv_id = Repo.one(from(c in Conversation, order_by: [desc: c.id], limit: 1, select: c.id))

      stored = message_entries(conv_id) |> Enum.map(&inspect(&1.data))

      for part <- ["first part", "second part", "third part"] do
        assert Enum.any?(stored, &(&1 =~ part)), "#{part} missing from #{inspect(stored)}"
      end

      refute Enum.any?(stored, &(&1 =~ "y.png"))
    end

    test "a user message with null content does not crash the request" do
      conn =
        request(:post, "/v1/chat/completions", %{
          "model" => "super-pi-code",
          "messages" => [%{"role" => "user", "content" => nil}]
        })

      assert conn.status in 200..499
      assert %{} = json(conn)
    end

    test "with no user message the request still answers" do
      conn =
        request(:post, "/v1/chat/completions", %{
          "model" => "super-pi-code",
          "messages" => [%{"role" => "system", "content" => "You are terse."}]
        })

      assert conn.status in 200..499
      assert %{} = json(conn)
    end

    test "an empty messages list answers without a crash" do
      conn =
        request(:post, "/v1/chat/completions", %{"model" => "super-pi-code", "messages" => []})

      assert conn.status in 200..499
      assert %{} = json(conn)
    end
  end

  describe "POST /v1/chat/completions: choosing the conversation" do
    test "with no id, every request starts a conversation" do
      before = conversation_count()
      assert chat().status == 200
      assert chat().status == 200
      assert conversation_count() == before + 2
    end

    for {label, header} <- [{"x-session-id", "x-session-id"}, {"session-id", "session-id"}] do
      test "the #{label} header keeps one conversation across requests" do
        before = conversation_count()
        headers = [{unquote(header), "sess-#{System.unique_integer([:positive])}"}]

        assert chat(%{}, headers, "one").status == 200
        assert chat(%{}, headers, "two").status == 200

        assert conversation_count() == before + 1
      end
    end

    test "the session_id body field keeps one conversation too" do
      before = conversation_count()
      id = "body-sess-#{System.unique_integer([:positive])}"

      assert chat(%{"session_id" => id}).status == 200
      assert chat(%{"session_id" => id}).status == 200
      assert conversation_count() == before + 1
    end

    test "two session ids are two conversations" do
      before = conversation_count()
      n = System.unique_integer([:positive])

      assert chat(%{}, [{"x-session-id", "a-#{n}"}]).status == 200
      assert chat(%{}, [{"x-session-id", "b-#{n}"}]).status == 200
      assert conversation_count() == before + 2
    end

    test "x-conversation-id attaches to an existing conversation and appends to it" do
      conv = Storage.create_conversation!()
      before = conversation_count()

      assert chat(%{}, [{"x-conversation-id", Integer.to_string(conv.id)}], "attached").status ==
               200

      assert conversation_count() == before
      assert Enum.any?(message_entries(conv.id), &(inspect(&1.data) =~ "attached"))
    end

    test "the conversation_id body field attaches too" do
      conv = Storage.create_conversation!()
      before = conversation_count()

      assert chat(%{"conversation_id" => conv.id}).status == 200
      assert chat(%{"conversation_id" => Integer.to_string(conv.id)}).status == 200
      assert conversation_count() == before
    end

    test "a conversation id that does not exist starts a new conversation" do
      before = conversation_count()
      assert chat(%{}, [{"x-conversation-id", "99999999"}]).status == 200
      assert conversation_count() == before + 1
    end

    test "a conversation id that is not a number starts a new conversation" do
      before = conversation_count()

      for bad <- ["abc", "12abc", "1.5"] do
        assert chat(%{}, [{"x-conversation-id", bad}]).status == 200
      end

      assert conversation_count() == before + 3
    end

    test "a session id wins over a conversation id" do
      conv = Storage.create_conversation!()
      before = conversation_count()
      n = System.unique_integer([:positive])

      headers = [{"x-session-id", "s-#{n}"}, {"x-conversation-id", Integer.to_string(conv.id)}]
      assert chat(%{}, headers).status == 200
      assert conversation_count() == before + 1
    end
  end

  describe "POST /v1/chat/completions: execution mode" do
    test "an unknown mode in the header is ignored, not an error" do
      assert chat(%{}, [{"x-super-pi-mode", "no-such-mode"}]).status == 200
    end

    test "a known mode in the body is accepted" do
      assert chat(%{"execution_mode" => "plan"}).status == 200
    end

    test "the mode on an existing conversation never goes above the remote ceiling" do
      # The conversation came from the CLI or RPC, so it may carry the highest mode.
      conv = Storage.create_conversation!(agent: %{"maxExecutionMode" => "auto"})

      headers = [
        {"x-conversation-id", Integer.to_string(conv.id)},
        {"x-super-pi-mode", "auto"}
      ]

      assert chat(%{}, headers).status == 200

      ceiling = SuperPi.Plugins.Permissions.remote_mode("auto")
      agent = SuperPi.Durable.Doc.snapshot("conversation", conv.id, "pi.agent")
      assert agent["maxExecutionMode"] == ceiling

      assert SuperPi.ExecutionMode.rank_of(agent["executionMode"]) <=
               SuperPi.ExecutionMode.rank_of(ceiling)
    end
  end

  describe "POST /v1/chat/completions: Idempotency-Key" do
    test "a retry with the same key and session starts one turn" do
      headers = [
        {"x-session-id", "idem-#{System.unique_integer([:positive])}"},
        {"idempotency-key", "key-1"}
      ]

      assert chat(%{}, headers, "same prompt").status == 200
      assert chat(%{}, headers, "same prompt").status == 200

      conv_id = Repo.one(from(c in Conversation, order_by: [desc: c.id], limit: 1, select: c.id))

      # The reply of the mock model may echo the prompt, so count the user messages only.
      prompts =
        message_entries(conv_id)
        |> Enum.filter(&(&1.data["role"] == "user" and inspect(&1.data) =~ "same prompt"))

      assert length(prompts) == 1
    end
  end

  describe "authentication" do
    setup do
      saved = Application.fetch_env(:super_pi, :gateway_tokens)
      Application.put_env(:super_pi, :gateway_tokens, alice: "tok-a")

      on_exit(fn ->
        case saved do
          {:ok, v} -> Application.put_env(:super_pi, :gateway_tokens, v)
          :error -> Application.delete_env(:super_pi, :gateway_tokens)
        end
      end)
    end

    test "the probes stay open" do
      for path <- ["/", "/health", "/ready"], do: assert(request(:get, path).status == 200)
    end

    test "every other route needs a bearer token" do
      for {method, path} <- [{:get, "/v1/models"}, {:get, "/metrics"}, {:get, "/cluster"}] do
        conn = request(method, path)
        assert conn.status == 401, path
        assert get_resp_header(conn, "www-authenticate") == ["Bearer"]
        assert %{"error" => %{"code" => "invalid_api_key"}} = json(conn)
      end
    end

    test "a wrong token and a wrong scheme are refused" do
      assert request(:get, "/v1/models", nil, [{"authorization", "Bearer wrong"}]).status == 401
      assert request(:get, "/v1/models", nil, [{"authorization", "Basic tok-a"}]).status == 401
    end

    test "the right token is accepted" do
      assert request(:get, "/v1/models", nil, [{"authorization", "Bearer tok-a"}]).status == 200
      assert request(:get, "/metrics", nil, [{"authorization", "Bearer tok-a"}]).status == 200
    end

    test "a refused chat request creates no conversation" do
      before = conversation_count()
      assert chat().status == 401
      assert conversation_count() == before
    end
  end

  describe "handle_errors/2" do
    test "formats exception reasons as a 400 OpenAI error" do
      conn =
        conn(:post, "/v1/chat/completions")
        |> Router.handle_errors(%{
          kind: :error,
          reason: %RuntimeError{message: "boom"},
          stack: []
        })

      assert conn.status == 400

      assert %{
               "error" => %{
                 "code" => "invalid_request",
                 "type" => "invalid_request_error",
                 "message" => "Bad Request: boom"
               }
             } = json(conn)
    end

    test "formats non-exception reasons safely without crashing" do
      conn =
        conn(:post, "/v1/chat/completions")
        |> Router.handle_errors(%{kind: :throw, reason: :unexpected_throw, stack: []})

      assert conn.status == 400

      assert %{
               "error" => %{
                 "code" => "invalid_request",
                 "type" => "invalid_request_error",
                 "message" => "Bad Request: :unexpected_throw"
               }
             } = json(conn)
    end
  end

  describe "POST /v1/chat/completions: ephemeral title generation" do
    test "returns a sync completion without creating a conversation" do
      before = conversation_count()

      conn =
        request(:post, "/v1/chat/completions", %{
          "model" => "super-pi-code",
          "messages" => [
            %{"role" => "system", "content" => "You are a title generator for chats."},
            %{"role" => "user", "content" => "Help me refactor router.ex"}
          ]
        })

      assert conn.status == 200
      assert conversation_count() == before

      assert %{
               "id" => "chatcmpl-title-" <> _,
               "object" => "chat.completion",
               "choices" => [
                 %{
                   "index" => 0,
                   "message" => %{"role" => "assistant", "content" => title},
                   "finish_reason" => "stop"
                 }
               ]
             } = json(conn)

      assert is_binary(title) and title != ""
    end

    test "streams SSE chunks and [DONE] without creating a conversation" do
      before = conversation_count()

      conn =
        request(:post, "/v1/chat/completions", %{
          "model" => "super-pi-code",
          "stream" => true,
          "messages" => [
            %{"role" => "system", "content" => "You are a title generator for chats."},
            %{"role" => "user", "content" => "Help me refactor router.ex"}
          ]
        })

      assert conn.status == 200
      assert conversation_count() == before
      assert ["text/event-stream" <> _] = get_resp_header(conn, "content-type")
      assert conn.resp_body =~ "chatcmpl-title-"
      assert conn.resp_body =~ "data: [DONE]\n\n"
    end
  end
end
