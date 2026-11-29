defmodule SuperPi.UI.PermissionPromptTest do
  use SuperPi.DataCase, async: false

  alias SuperPi.Durable.Storage
  alias SuperPi.UI.{Broker, PermissionPrompt}

  # Registers a process as a responder of the conversation. It leaves when the test ends.
  defp register_responder(conv_id) do
    test_pid = self()

    pid =
      spawn(fn ->
        Broker.register_responder(conv_id)
        send(test_pid, :registered)
        SuperPi.Testing.Wait.hang()
      end)

    assert_receive :registered, 5_000
    on_exit(fn -> Process.exit(pid, :kill) end)
    pid
  end

  describe "enabled?/1" do
    test "prompts are on unless the setting is false" do
      assert PermissionPrompt.enabled?(%{})
      assert PermissionPrompt.enabled?(%{"interactive_prompts" => true})
      assert PermissionPrompt.enabled?(%{"interactive_prompts" => nil})
      refute PermissionPrompt.enabled?(%{"interactive_prompts" => false})
    end
  end

  describe "parse/1" do
    test "reads the four option ids" do
      for id <- ~w(allow_once allow_always reject_once reject_always) do
        assert PermissionPrompt.parse(id) == String.to_existing_atom(id)
      end
    end

    test "reads the wrapped shapes of the clients" do
      assert PermissionPrompt.parse(%{"option_id" => "allow_once"}) == :allow_once
      assert PermissionPrompt.parse(%{"optionId" => "reject_once"}) == :reject_once
      assert PermissionPrompt.parse(%{"selected" => "allow_always"}) == :allow_always

      assert PermissionPrompt.parse(%{
               "outcome" => %{"outcome" => "selected", "optionId" => "reject_always"}
             }) == :reject_always
    end

    test "fails closed on anything else" do
      for bad <- [
            nil,
            "yes",
            "ALLOW_ONCE",
            1,
            [],
            %{},
            %{"outcome" => "cancelled"},
            %{"option_id" => "nope"}
          ] do
        assert PermissionPrompt.parse(bad) == :unavailable, inspect(bad)
      end
    end
  end

  describe "available?/2" do
    test "needs a conversation" do
      refute PermissionPrompt.available?(nil, %{})
    end

    test "needs a responder for the conversation" do
      conv = Storage.create_conversation!()
      refute PermissionPrompt.available?(conv.id, %{})

      register_responder(conv.id)
      assert PermissionPrompt.available?(conv.id, %{})
      refute PermissionPrompt.available?(conv.id, %{"interactive_prompts" => false})
    end
  end

  describe "ask/2" do
    setup do
      conv = Storage.create_conversation!()
      Phoenix.PubSub.subscribe(SuperPi.PubSub, "conversation:#{conv.id}")
      %{conv: conv}
    end

    test "is :unavailable when nobody can answer", %{conv: conv} do
      ctx = %{conversation_id: conv.id, tool_call_id: "c1", turn_id: 1}
      assert PermissionPrompt.ask(ctx, %{"tool_name" => "bash"}) == :unavailable
    end

    test "is :unavailable without a conversation" do
      assert PermissionPrompt.ask(%{}, %{"tool_name" => "bash"}) == :unavailable
    end

    test "sends the tool call as a permission_request and returns the answer", %{conv: conv} do
      register_responder(conv.id)
      ctx = %{conversation_id: conv.id, tool_call_id: "call-9", turn_id: 4}

      asker =
        Task.async(fn ->
          PermissionPrompt.ask(ctx, %{
            "tool_name" => "bash",
            "arguments" => %{"command" => "rm x"},
            "reason" => "destructive",
            "risk" => "high",
            "ignored" => "dropped"
          })
        end)

      assert_receive {:conversation_event, _, %{"type" => "permission_request"} = event}, 5_000

      assert %{
               "tool_call_id" => "call-9",
               "tool_name" => "bash",
               "arguments" => %{"command" => "rm x"},
               "reason" => "destructive",
               "risk" => "high",
               "request_id" => request_id,
               "options" => options
             } = event

      assert Enum.map(options, & &1["option_id"]) ==
               ~w(allow_once allow_always reject_once reject_always)

      refute Map.has_key?(event, "ignored")

      assert :ok = Broker.respond(request_id, %{"outcome" => %{"optionId" => "allow_once"}})
      assert Task.await(asker, 5_000) == :allow_once
    end

    test "uses the options of the caller when it gives some", %{conv: conv} do
      register_responder(conv.id)
      ctx = %{conversation_id: conv.id, tool_call_id: "c"}
      only = [%{"option_id" => "reject_once", "name" => "No", "kind" => "reject_once"}]

      asker = Task.async(fn -> PermissionPrompt.ask(ctx, %{"options" => only}) end)

      assert_receive {:conversation_event, _, %{"type" => "permission_request"} = event}, 5_000
      assert event["options"] == only
      Broker.respond(event["request_id"], "reject_once")
      assert Task.await(asker, 5_000) == :reject_once
    end

    test "an unreadable answer is :unavailable", %{conv: conv} do
      register_responder(conv.id)
      ctx = %{conversation_id: conv.id, tool_call_id: "c"}
      asker = Task.async(fn -> PermissionPrompt.ask(ctx, %{"tool_name" => "bash"}) end)

      assert_receive {:conversation_event, _, %{"type" => "permission_request"} = event}, 5_000
      Broker.respond(event["request_id"], "maybe")
      assert Task.await(asker, 5_000) == :unavailable
    end

    test "a cancelled question is :unavailable", %{conv: conv} do
      register_responder(conv.id)
      ctx = %{conversation_id: conv.id, tool_call_id: "c"}
      asker = Task.async(fn -> PermissionPrompt.ask(ctx, %{"tool_name" => "bash"}) end)

      assert_receive {:conversation_event, _, %{"type" => "permission_request"}}, 5_000
      Broker.cancel_pending(conv.id)
      assert Task.await(asker, 5_000) == :unavailable
    end

    test "a question that times out is :unavailable", %{conv: conv} do
      register_responder(conv.id)
      previous = Application.get_env(:super_pi, :permission_prompt_timeout_ms)
      Application.put_env(:super_pi, :permission_prompt_timeout_ms, 1)

      on_exit(fn ->
        if previous,
          do: Application.put_env(:super_pi, :permission_prompt_timeout_ms, previous),
          else: Application.delete_env(:super_pi, :permission_prompt_timeout_ms)
      end)

      ctx = %{conversation_id: conv.id, tool_call_id: "c"}
      assert PermissionPrompt.ask(ctx, %{"tool_name" => "bash"}) == :unavailable
    end
  end
end
