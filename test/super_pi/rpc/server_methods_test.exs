defmodule SuperPi.RPC.ServerMethodsTest do
  @moduledoc """
  `SuperPi.RPC.Server` method by method, through `handle_rpc_payload/2`: parameter validation,
  the reply of each method, and the error codes. The transport (sockets, stdio, backpressure)
  has its own files (`server_test.exs`, `server_socket_test.exs`).
  """
  use SuperPi.DataCase, async: false

  alias SuperPi.Durable.{Doc, Storage}
  alias SuperPi.RPC.Server
  alias SuperPi.UI.Broker

  defp call(method, params, state \\ Server.new_client_state(), id \\ 1) do
    payload =
      Jason.encode!(%{"jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params})

    Server.handle_rpc_payload(payload, state)
  end

  defp result!(method, params, state \\ Server.new_client_state()) do
    assert {%{"result" => result}, _state, _notifs} = call(method, params, state)
    result
  end

  defp error!(method, params, state \\ Server.new_client_state()) do
    assert {%{"error" => error}, _state, _notifs} = call(method, params, state)
    error
  end

  describe "the JSON-RPC envelope" do
    test "text that is not JSON gets a parse error with a null id" do
      assert {%{"id" => nil, "error" => %{"code" => -32700}}, _, []} =
               Server.handle_rpc_payload("{not json", Server.new_client_state())
    end

    test "JSON that is not an object gets an invalid-request error" do
      for payload <- ["[1,2]", "42", ~s("text"), "null"] do
        assert {%{"id" => nil, "error" => %{"code" => -32600, "message" => "Invalid Request"}}, _,
                []} = Server.handle_rpc_payload(payload, Server.new_client_state()),
               payload
      end
    end

    test "an unknown method gets method-not-found, and a notification gets nothing" do
      assert %{"code" => -32601, "message" => "Method not found: session.nope"} =
               error!("session.nope", %{})

      payload = Jason.encode!(%{"jsonrpc" => "2.0", "method" => "session.nope"})
      assert {nil, _, []} = Server.handle_rpc_payload(payload, Server.new_client_state())
    end

    test "every reply carries the version and the request id" do
      assert {%{"jsonrpc" => "2.0", "id" => "abc"}, _, _} =
               call(
                 "session.context",
                 %{"conversation_id" => Storage.create_conversation!().id},
                 Server.new_client_state(),
                 "abc"
               )
    end
  end

  describe "parameter validation" do
    @needs_conversation ~w(session.submit session.fork session.compact session.context
                           session.watch session.cancel session.configure)

    for method <- @needs_conversation do
      test "#{method} rejects params that are not an object" do
        for bad <- [[], "text", 5] do
          assert %{"code" => -32602, "message" => msg} = error!(unquote(method), bad)
          assert msg =~ "params must be an object"
        end
      end

      test "#{method} rejects a conversation_id that is not an integer" do
        for bad <- ["1", 1.5, nil, [1]] do
          params = %{"conversation_id" => bad, "text" => "x", "at_entry_id" => 1, "batch_id" => 1}
          assert %{"code" => -32602, "message" => msg} = error!(unquote(method), params)
          assert msg =~ "conversation_id must be an integer"
        end
      end
    end

    test "session.fork needs an integer at_entry_id" do
      assert %{"code" => -32602, "message" => msg} =
               error!("session.fork", %{"conversation_id" => 1, "at_entry_id" => "9"})

      assert msg =~ "at_entry_id must be an integer"
    end

    test "session.ack needs an integer batch_id" do
      assert %{"code" => -32602, "message" => msg} = error!("session.ack", %{"batch_id" => "1"})
      assert msg =~ "batch_id must be an integer"
      assert %{"code" => -32602} = error!("session.ack", [])
    end

    test "session.configure needs an agent that is an object" do
      assert %{"code" => -32602, "message" => msg} =
               error!("session.configure", %{"conversation_id" => 1, "agent" => "plan"})

      assert msg =~ "agent must be an object"
    end

    test "ui.respond needs a request_id and a value" do
      assert %{"code" => -32602, "message" => m1} = error!("ui.respond", %{"value" => 1})
      assert m1 =~ "request_id is required"
      assert %{"code" => -32602, "message" => m2} = error!("ui.respond", %{"request_id" => "r"})
      assert m2 =~ "value is required"
      assert %{"code" => -32602} = error!("ui.respond", [])
    end

    test "a request that fails validation leaves the client state unchanged" do
      state = Server.new_client_state()
      assert {%{"error" => _}, ^state, []} = call("session.watch", %{}, state)
    end
  end

  describe "session.open" do
    test "creates a conversation and returns its id, the seq and the agent" do
      result = result!("session.open", %{})
      assert is_integer(result["conversation_id"])
      assert is_integer(result["seq"])
      assert is_map(result["agent"])
      assert Repo.get(SuperPi.Durable.Schemas.Conversation, result["conversation_id"])
    end

    test "an unknown harness is an invalid-params error" do
      assert %{"code" => -32602, "message" => "Unknown harness:" <> _} =
               error!("session.open", %{"harness" => "no-such-harness"})
    end

    test "a conversation id that does not exist is a not-found error on the wire" do
      # The method throws the error. The connection loop turns it into a reply.
      assert catch_throw(call("session.open", %{"conversation_id" => 999_999})) ==
               {:rpc_error, -32004, "Conversation not found: 999999"}

      {:ok, server} = Server.start_link(port: 0)

      {:ok, sock} =
        :gen_tcp.connect(~c"127.0.0.1", Server.port(server), [
          :binary,
          packet: :line,
          active: false
        ])

      on_exit(fn -> :gen_tcp.close(sock) end)

      request =
        Jason.encode!(%{
          "jsonrpc" => "2.0",
          "id" => 5,
          "method" => "session.open",
          "params" => %{"conversation_id" => 999_999}
        })

      :ok = :gen_tcp.send(sock, request <> "\n")
      assert {:ok, line} = :gen_tcp.recv(sock, 0, 5_000)

      assert %{
               "id" => 5,
               "error" => %{"code" => -32004, "message" => "Conversation not found: 999999"}
             } =
               Jason.decode!(line)
    end

    test "reopening an existing conversation returns the same id" do
      %{"conversation_id" => id} = result!("session.open", %{})
      assert %{"conversation_id" => ^id} = result!("session.open", %{"conversation_id" => id})
    end

    test "an agent patch on an existing conversation is applied" do
      %{"conversation_id" => id} = result!("session.open", %{})

      result =
        result!("session.open", %{
          "conversation_id" => id,
          "agent" => %{"model" => "super-pi-fast"}
        })

      assert result["agent"]["model"] == "super-pi-fast"
    end

    test "an empty agent patch changes nothing" do
      %{"conversation_id" => id, "agent" => before} = result!("session.open", %{})

      %{"agent" => after_open} =
        result!("session.open", %{"conversation_id" => id, "agent" => %{}})

      # The machine of the first open may still add derived keys (tool providers), so compare
      # the keys that the caller can set.
      keys = ~w(model effort executionMode maxExecutionMode profile systemSections)
      assert Map.take(after_open, keys) == Map.take(before, keys)
    end

    test "a draining node refuses new sessions" do
      SuperPi.Drain.stop_accepting()
      on_exit(&SuperPi.Drain.resume/0)

      assert %{"code" => -32005, "message" => msg} = error!("session.open", %{})
      assert msg =~ "shutting down"
    end
  end

  describe "session.submit when draining" do
    test "refuses new turns" do
      %{"conversation_id" => id} = result!("session.open", %{})
      SuperPi.Drain.stop_accepting()
      on_exit(&SuperPi.Drain.resume/0)

      assert %{"code" => -32005} =
               error!("session.submit", %{"conversation_id" => id, "text" => "hi"})
    end
  end

  describe "session.fork" do
    test "forks at an entry and names the parent" do
      conv = Storage.create_conversation!()
      entry = Storage.append_entry!(conv.id, "pi.message", %{"role" => "user", "content" => "hi"})

      result = result!("session.fork", %{"conversation_id" => conv.id, "at_entry_id" => entry.id})

      assert result["parent_conversation_id"] == conv.id
      assert result["parent_entry_id"] == entry.id
      assert is_integer(result["conversation_id"]) and result["conversation_id"] != conv.id
      assert is_integer(result["seq"])
    end

    test "an entry that does not exist is an invalid-params error" do
      conv = Storage.create_conversation!()

      assert %{"code" => -32602, "message" => "Cannot fork: :entry_not_found"} =
               error!("session.fork", %{"conversation_id" => conv.id, "at_entry_id" => 999_999})
    end
  end

  describe "session.compact" do
    test "reports a no-op for a conversation with nothing to compact" do
      conv = Storage.create_conversation!()

      assert %{"compacted" => false, "reason" => "noop"} =
               result!("session.compact", %{"conversation_id" => conv.id})
    end
  end

  describe "session.context" do
    test "returns the derived messages, system sections and tools" do
      conv = Storage.create_conversation!()
      Storage.append_entry!(conv.id, "pi.message", %{"role" => "user", "content" => "hello"})

      result = result!("session.context", %{"conversation_id" => conv.id})

      assert result["conversation_id"] == conv.id
      assert [%{"role" => "user"} | _] = result["messages"]
      assert is_list(result["system_sections"])
      assert is_list(result["tools"])
    end

    test "an empty conversation has no messages" do
      conv = Storage.create_conversation!()
      assert %{"messages" => []} = result!("session.context", %{"conversation_id" => conv.id})
    end
  end

  describe "session.watch" do
    test "subscribes the client and queues a watch_started event" do
      conv = Storage.create_conversation!()
      state = Server.new_client_state()

      assert {%{"result" => %{"watching" => id, "max_in_flight" => 2}}, next, notifs} =
               call("session.watch", %{"conversation_id" => conv.id}, state)

      assert id == conv.id
      assert MapSet.member?(next.watched_conversations, conv.id)

      assert [%{"method" => "session.event", "params" => params}] = notifs
      assert params["events"] |> List.wrap() |> inspect() =~ "watch_started"
    end

    test "watching twice keeps one subscription" do
      conv = Storage.create_conversation!()
      {_, once, _} = call("session.watch", %{"conversation_id" => conv.id})
      {%{"result" => _}, twice, _} = call("session.watch", %{"conversation_id" => conv.id}, once)

      assert MapSet.size(twice.watched_conversations) == 1

      SuperPi.Event.publish(SuperPi.Event.turn_started(conv.id, 1, 0))
      assert_receive {:conversation_event, _, %{"type" => "turn_started"}}, 5_000
      refute_receive {:conversation_event, _, %{"type" => "turn_started"}}, 100
    end

    test "an interactive watcher can answer questions" do
      conv = Storage.create_conversation!()
      refute Broker.responder?(conv.id)

      call("session.watch", %{"conversation_id" => conv.id, "interactive" => true})
      assert Broker.responder?(conv.id)
    end

    test "a plain watcher cannot" do
      conv = Storage.create_conversation!()
      call("session.watch", %{"conversation_id" => conv.id})
      refute Broker.responder?(conv.id)
    end
  end

  describe "session.ack" do
    test "answers with the acked batch id" do
      assert %{"acked" => 42} = result!("session.ack", %{"batch_id" => 42})
    end

    test "a notification gets no reply" do
      payload =
        Jason.encode!(%{
          "jsonrpc" => "2.0",
          "method" => "session.ack",
          "params" => %{"batch_id" => 1}
        })

      assert {nil, _, _} = Server.handle_rpc_payload(payload, Server.new_client_state())
    end
  end

  describe "ui.respond" do
    test "an unknown request id is a not-found error" do
      assert %{"code" => -32004, "message" => "No question is waiting under request_id nope"} =
               error!("ui.respond", %{"request_id" => "nope", "value" => "x"})
    end

    test "answers a waiting question" do
      conv = Storage.create_conversation!()
      Phoenix.PubSub.subscribe(SuperPi.PubSub, "conversation:#{conv.id}")
      call("session.watch", %{"conversation_id" => conv.id, "interactive" => true})

      asker = Task.async(fn -> Broker.ask(conv.id, %{"kind" => "questionnaire"}, 30_000) end)

      assert_receive {:conversation_event, _, %{"type" => "ui_request", "request_id" => rid}},
                     5_000

      assert %{"resolved" => ^rid} =
               result!("ui.respond", %{"request_id" => rid, "value" => "yes"})

      assert {:ok, "yes"} = Task.await(asker, 5_000)
    end

    test "a null value is a valid answer" do
      conv = Storage.create_conversation!()
      Phoenix.PubSub.subscribe(SuperPi.PubSub, "conversation:#{conv.id}")
      call("session.watch", %{"conversation_id" => conv.id, "interactive" => true})

      asker = Task.async(fn -> Broker.ask(conv.id, %{"kind" => "questionnaire"}, 30_000) end)

      assert_receive {:conversation_event, _, %{"type" => "ui_request", "request_id" => rid}},
                     5_000

      assert %{"resolved" => ^rid} = result!("ui.respond", %{"request_id" => rid, "value" => nil})
      assert {:ok, nil} = Task.await(asker, 5_000)
    end
  end

  describe "session.cancel" do
    test "without a running machine, publishes turn_cancelled itself" do
      conv = Storage.create_conversation!()
      Phoenix.PubSub.subscribe(SuperPi.PubSub, "conversation:#{conv.id}")

      assert %{"cancelled" => id, "status" => "ok"} =
               result!("session.cancel", %{"conversation_id" => conv.id})

      assert id == conv.id
      assert_receive {:conversation_event, _, %{"type" => "turn_cancelled"}}, 5_000
    end

    test "ends a question that waits for an answer" do
      conv = Storage.create_conversation!()
      Phoenix.PubSub.subscribe(SuperPi.PubSub, "conversation:#{conv.id}")
      call("session.watch", %{"conversation_id" => conv.id, "interactive" => true})

      asker = Task.async(fn -> Broker.ask(conv.id, %{"kind" => "questionnaire"}, 30_000) end)
      assert_receive {:conversation_event, _, %{"type" => "ui_request"}}, 5_000

      result!("session.cancel", %{"conversation_id" => conv.id})
      assert {:error, :cancelled} = Task.await(asker, 5_000)
    end
  end

  describe "session.configure" do
    test "merges the patch into the agent and returns the result" do
      conv = Storage.create_conversation!()

      result =
        result!("session.configure", %{
          "conversation_id" => conv.id,
          "agent" => %{"model" => "super-pi-fast"}
        })

      assert result["conversation_id"] == conv.id
      assert result["agent"]["model"] == "super-pi-fast"
      assert is_integer(result["seq"])
      assert Doc.snapshot("conversation", conv.id, "pi.agent")["model"] == "super-pi-fast"
    end

    test "without an agent, returns the agent as it is" do
      conv = Storage.create_conversation!(agent: %{"model" => "super-pi-fast"})

      assert %{"agent" => %{"model" => "super-pi-fast"}} =
               result!("session.configure", %{"conversation_id" => conv.id})
    end

    test "a remote client cannot raise its own execution mode" do
      conv = Storage.create_conversation!()

      result =
        result!("session.configure", %{
          "conversation_id" => conv.id,
          "agent" => %{"executionMode" => "auto"}
        })

      assert result["agent"]["executionMode"] == SuperPi.Plugins.Permissions.remote_mode("auto")
    end
  end

  describe "workspace.metadata" do
    for method <- ["workspace.metadata", "metadata"] do
      test "#{method} lists the models, the agents and the slash commands" do
        result = result!(unquote(method), %{})

        assert is_list(result["models"]) and result["models"] != []
        assert is_list(result["agents"])
        assert Enum.any?(result["slash_commands"], &(&1["name"] == "/goal"))
      end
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

    test "a method other than auth.login needs a login first" do
      state = Server.new_client_state()

      for {method, params} <- [
            {"session.open", %{}},
            {"session.context", %{"conversation_id" => 1}},
            {"ui.respond", %{"request_id" => "r", "value" => 1}}
          ] do
        assert %{"code" => -32001, "message" => "Unauthorized:" <> _} =
                 error!(method, params, state),
               method
      end
    end

    test "auth.login with a wrong token is refused and the client stays logged out" do
      state = Server.new_client_state()

      assert {%{"error" => %{"code" => -32001, "message" => "Unauthorized: invalid token"}}, next,
              []} = call("auth.login", %{"token" => "wrong"}, state)

      assert next == state
    end

    test "auth.login with the right token names the principal and opens the methods" do
      assert {%{"result" => %{"principal" => principal}}, state, []} =
               call("auth.login", %{"token" => "tok-a"})

      assert is_binary(principal)
      assert %{"conversation_id" => _} = result!("session.open", %{}, state)
    end

    test "a conversation of another principal answers like a missing one" do
      {_, alice, _} = call("auth.login", %{"token" => "tok-a"})
      %{"conversation_id" => id} = result!("session.open", %{}, alice)

      Application.put_env(:super_pi, :gateway_tokens, alice: "tok-a", bob: "tok-b")
      {_, bob, _} = call("auth.login", %{"token" => "tok-b"})

      assert %{"code" => -32004, "message" => "Conversation not found: " <> _} =
               error!("session.context", %{"conversation_id" => id}, bob)
    end
  end
end
