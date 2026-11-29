defmodule SuperPi.MCP.ServerTest do
  use SuperPi.DataCase, async: false

  alias SuperPi.MCP.Server

  defp call(request) do
    {:ok, Server.handle_mcp_line(Jason.encode!(request), %{})}
  rescue
    e -> {:raised, e}
  end

  defp rpc(id, method, params),
    do: %{"jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params}

  describe "malformed requests must produce JSON-RPC errors, not raise" do
    setup do
      SuperPi.Tools.ensure_catalog_ets!()

      # These tests read and write files in the system temp dir, outside the workspace.
      # Direct tool calls now pass the permission policy, so they lift the confinement.
      saved = Application.fetch_env(:super_pi, :permissions)
      Application.put_env(:super_pi, :permissions, allowNonWorkspaceAccess: true)

      on_exit(fn ->
        case saved do
          {:ok, v} -> Application.put_env(:super_pi, :permissions, v)
          :error -> Application.delete_env(:super_pi, :permissions)
        end
      end)

      :ok
    end

    @bad_requests [
      {"initialize with null params", "initialize", nil},
      {"initialize with list params", "initialize", []},
      {"tools/call with null arguments", "tools/call", %{"name" => "read", "arguments" => nil}},
      {"tools/call with list arguments", "tools/call", %{"name" => "read", "arguments" => []}},
      {"tools/call with a non-string tool name", "tools/call",
       %{"name" => 123, "arguments" => %{}}},
      {"tools/call with a non-string path", "tools/call",
       %{"name" => "read", "arguments" => %{"path" => 123}}}
    ]

    for {label, method, params} <- @bad_requests do
      test label do
        outcome = call(rpc(1, unquote(method), unquote(Macro.escape(params))))

        assert {:ok, {:reply, reply, _state}} = outcome, "handler raised: #{inspect(outcome)}"

        # A tool-level failure may legitimately be reported as an isError result.
        assert is_map(reply["error"]) or get_in(reply, ["result", "isError"]) == true,
               "expected an error reply, got: #{inspect(reply)}"
      end
    end

    @missing_params [
      {"tools/call without a name", "tools/call", %{"arguments" => %{}}},
      {"tools/call with null params", "tools/call", nil},
      {"resources/read without a uri", "resources/read", %{}}
    ]

    for {label, method, params} <- @missing_params do
      test "#{label} is -32602 (invalid params), not -32601 (method not found)" do
        {:ok, {:reply, reply, _}} = call(rpc(1, unquote(method), unquote(Macro.escape(params))))
        assert reply["error"]["code"] == -32602
      end
    end
  end

  describe "notifications get no reply" do
    setup do
      SuperPi.Tools.ensure_catalog_ets!()

      # These tests read and write files in the system temp dir, outside the workspace.
      # Direct tool calls now pass the permission policy, so they lift the confinement.
      saved = Application.fetch_env(:super_pi, :permissions)
      Application.put_env(:super_pi, :permissions, allowNonWorkspaceAccess: true)

      on_exit(fn ->
        case saved do
          {:ok, v} -> Application.put_env(:super_pi, :permissions, v)
          :error -> Application.delete_env(:super_pi, :permissions)
        end
      end)

      :ok
    end

    for method <- [
          "notifications/cancelled",
          "notifications/roots/list_changed",
          "notifications/progress"
        ] do
      test method do
        request = %{"jsonrpc" => "2.0", "method" => unquote(method), "params" => %{}}
        assert {:noreply, _state} = Server.handle_mcp_line(Jason.encode!(request), %{})
      end
    end
  end

  describe "tool output must be JSON-encodable" do
    setup do
      SuperPi.Tools.ensure_catalog_ets!()

      # These tests read and write files in the system temp dir, outside the workspace.
      # Direct tool calls now pass the permission policy, so they lift the confinement.
      saved = Application.fetch_env(:super_pi, :permissions)
      Application.put_env(:super_pi, :permissions, allowNonWorkspaceAccess: true)

      on_exit(fn ->
        case saved do
          {:ok, v} -> Application.put_env(:super_pi, :permissions, v)
          :error -> Application.delete_env(:super_pi, :permissions)
        end
      end)

      :ok
    end

    test "reading a file with invalid UTF-8 still yields an encodable reply" do
      path = Path.join(System.tmp_dir!(), "mcp_bin_#{System.unique_integer([:positive])}.bin")
      File.write!(path, <<255, 254, 253, 0, 200>>)
      on_exit(fn -> File.rm(path) end)

      {:ok, {:reply, reply, _}} =
        call(rpc(1, "tools/call", %{"name" => "read", "arguments" => %{"path" => path}}))

      assert {:ok, _json} = Jason.encode(reply),
             "run_stdio would crash in Jason.encode!/1 on this reply"
    end
  end

  defp call(method, params) do
    req = %{"jsonrpc" => "2.0", "id" => 1, "method" => method, "params" => params}
    {:reply, reply, _state} = Server.handle_mcp_line(Jason.encode!(req), %{})
    reply
  end

  defp machine_keys do
    SuperPi.Conversation.Locator.all()
    |> Enum.map(fn {id, _pid} -> {:conversation_machine, id} end)
    |> MapSet.new()
  end

  describe "harness_task machine cleanup" do
    test "no conversation machine remains registered after the call returns" do
      before = machine_keys()

      reply =
        call("tools/call", %{"name" => "harness_task", "arguments" => %{"prompt" => "hello"}})

      assert reply["result"]["isError"] == false

      leaked = MapSet.difference(machine_keys(), before)
      assert MapSet.size(leaked) == 0, "leaked machines: #{inspect(MapSet.to_list(leaked))}"
    end
  end

  describe "advertised capabilities" do
    test "prompts/get is implemented for a prompt listed by prompts/list" do
      listed = call("prompts/list", %{})
      [%{"name" => name} | _] = listed["result"]["prompts"]

      reply = call("prompts/get", %{"name" => name, "arguments" => %{"goal" => "refactor"}})

      assert is_map(reply["result"]), "prompts/get failed: #{inspect(reply["error"])}"
      assert is_list(reply["result"]["messages"])
    end

    test "resources/read for an unknown URI is error -32002" do
      reply = call("resources/read", %{"uri" => "superpi://workspace/does-not-exist"})

      assert reply["error"]["code"] == -32002
    end

    for method <- ["tools/list", "resources/list", "prompts/list"] do
      test "#{method} rejects an invalid cursor with -32602" do
        reply = call(unquote(method), %{"cursor" => "bogus-cursor"})

        assert reply["error"]["code"] == -32602
      end
    end
  end

  defp put_env(key, value) do
    old = Application.fetch_env(:super_pi, key)
    Application.put_env(:super_pi, key, value)

    on_exit(fn ->
      case old do
        {:ok, v} -> Application.put_env(:super_pi, key, v)
        :error -> Application.delete_env(:super_pi, key)
      end
    end)
  end

  describe "harness_task timeout and machine crash" do
    test "a turn that exceeds the timeout returns an error and the server keeps running" do
      put_env(:mcp_harness_task_timeout_ms, 300)

      put_env(:mcp_harness_task_opts,
        llm_responder: fn _p, _c -> SuperPi.Testing.Wait.hang() end
      )

      SuperPi.Tools.ensure_catalog_ets!()

      req = %{
        "jsonrpc" => "2.0",
        "id" => 1,
        "method" => "tools/call",
        "params" => %{"name" => "harness_task", "arguments" => %{"prompt" => "slow"}}
      }

      assert {:reply, %{"result" => result}, _state} =
               SuperPi.MCP.Server.handle_mcp_line(Jason.encode!(req), %{})

      assert result["isError"] == true
      assert [%{"text" => text}] = result["content"]
      assert text =~ "timed out"
    end

    test "a machine that crashes does not crash the caller" do
      put_env(:mcp_harness_task_opts, llm_responder: fn _p, _c -> exit(:boom) end)
      SuperPi.Tools.ensure_catalog_ets!()

      req = %{
        "jsonrpc" => "2.0",
        "id" => 1,
        "method" => "tools/call",
        "params" => %{"name" => "harness_task", "arguments" => %{"prompt" => "x"}}
      }

      assert {:reply, %{"result" => %{"isError" => true}}, _} =
               SuperPi.MCP.Server.handle_mcp_line(Jason.encode!(req), %{})
    end
  end
end
