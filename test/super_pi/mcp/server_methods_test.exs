defmodule SuperPi.MCP.ServerMethodsTest do
  @moduledoc """
  `SuperPi.MCP.Server` method by method: lifecycle, tools, resources and prompts, with the error
  code of each failure. Capabilities, annotations, harness selection and transcripts have their
  own files (`server_test.exs`, `server_surface_test.exs`, `server_negotiation_test.exs`).
  """
  use SuperPi.DataCase, async: false

  import ExUnit.CaptureIO

  alias SuperPi.Harness
  alias SuperPi.MCP.Server

  setup do
    SuperPi.Tools.ensure_catalog_ets!()
    :ok
  end

  defp rpc(state, method, params \\ %{}, id \\ 1) do
    request = %{"jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params}
    Server.handle_mcp_line(Jason.encode!(request), state)
  end

  defp reply!(state, method, params) do
    assert {:reply, reply, _state} = rpc(state, method, params)
    reply
  end

  defp result!(method, params \\ %{}, state \\ %{}) do
    assert %{"result" => result} = reply!(state, method, params)
    result
  end

  defp error!(method, params \\ %{}, state \\ %{}) do
    assert %{"error" => error} = reply!(state, method, params)
    error
  end

  describe "the JSON-RPC envelope" do
    test "text that is not JSON gets a parse error with a null id" do
      assert {:reply, %{"id" => nil, "error" => %{"code" => -32700}}, %{}} =
               Server.handle_mcp_line("{oops", %{})
    end

    test "valid JSON without the 2.0 marker or a method gets an invalid-request error" do
      for payload <- ["[]", "5", ~s({"method":"ping"}), ~s({"jsonrpc":"1.0","method":"ping"})] do
        assert {:reply, %{"id" => nil, "error" => %{"code" => -32600}}, _} =
                 Server.handle_mcp_line(payload, %{}),
               payload
      end
    end

    test "an unknown method gets method-not-found" do
      assert %{"code" => -32601, "message" => "Method not found: sampling/create"} =
               error!("sampling/create")
    end

    test "a request without params is handled as an empty object" do
      payload = Jason.encode!(%{"jsonrpc" => "2.0", "id" => 3, "method" => "ping"})
      assert {:reply, %{"id" => 3, "result" => %{}}, %{}} = Server.handle_mcp_line(payload, %{})
    end

    test "the reply echoes the request id, whatever its type" do
      for id <- [1, "abc", 0] do
        assert {:reply, %{"id" => ^id}, _} = rpc(%{}, "ping", %{}, id)
      end
    end
  end

  describe "initialize" do
    test "answers with the negotiated version, capabilities and server info" do
      result =
        result!("initialize", %{
          "protocolVersion" => "2025-03-26",
          "clientInfo" => %{"name" => "host"}
        })

      assert result["protocolVersion"] == "2025-03-26"
      assert %{"tools" => _, "resources" => _, "prompts" => _} = result["capabilities"]
      assert %{"name" => "super-pi-beam", "version" => _} = result["serverInfo"]
    end

    test "records the client info and the version in the connection state" do
      {:reply, _, state} =
        rpc(%{}, "initialize", %{
          "protocolVersion" => "2024-11-05",
          "clientInfo" => %{"name" => "h"}
        })

      assert state.client_info == %{"name" => "h"}
      assert state.protocol_version == "2024-11-05"
    end

    test "falls back to the newest version for one it does not know" do
      assert result!("initialize", %{"protocolVersion" => "1999-01-01"})["protocolVersion"] ==
               hd(Server.supported_versions())

      assert result!("initialize", %{})["protocolVersion"] == hd(Server.supported_versions())
    end

    test "params that are not an object are an error" do
      for bad <- [[], "text", 3] do
        assert %{"code" => -32602, "message" => msg} = error!("initialize", bad)
        assert msg =~ "requires an object"
      end
    end
  end

  describe "notifications and lifecycle messages" do
    test "any notifications/* message gets no reply and keeps the state" do
      state = %{marker: 1}

      for name <- ["notifications/initialized", "notifications/cancelled", "notifications/x/y"] do
        assert {:noreply, ^state} = rpc(state, name)
      end
    end

    test "ping answers with an empty result" do
      assert result!("ping") == %{}
    end

    test "exit stops the server" do
      assert {:stop, :normal, %{k: 1}} = rpc(%{k: 1}, "exit")
    end
  end

  describe "tools/list" do
    test "lists the eight tools with a schema each" do
      tools = result!("tools/list")["tools"]

      assert Enum.map(tools, & &1["name"]) ==
               ~w(read write edit bash grep find ls harness_task)

      assert Enum.all?(tools, &match?(%{"inputSchema" => %{"type" => "object"}}, &1))
    end

    test "harness_task offers the ids of the harnesses" do
      task = result!("tools/list")["tools"] |> Enum.find(&(&1["name"] == "harness_task"))

      assert task["inputSchema"]["properties"]["harness"]["enum"] ==
               Enum.map(Harness.list(), & &1.id())
    end

    test "a cursor is refused, because the list is one page" do
      assert %{"code" => -32602, "message" => "Invalid cursor"} =
               error!("tools/list", %{"cursor" => "next"})
    end

    test "a null cursor is the same as none" do
      assert %{"tools" => [_ | _]} = result!("tools/list", %{"cursor" => nil})
    end
  end

  describe "tools/call" do
    test "params that are not an object are an error" do
      assert %{"code" => -32602, "message" => msg} = error!("tools/call", "read")
      assert msg =~ "requires an object"
    end

    test "a missing name is an error" do
      assert %{"code" => -32602, "message" => "Missing required parameter 'name'"} =
               error!("tools/call", %{"arguments" => %{}})
    end

    test "a name that is not a string is a tool error, not a protocol error" do
      assert %{"isError" => true, "content" => [%{"text" => "Tool name must be a string"}]} =
               result!("tools/call", %{"name" => 42})
    end

    test "arguments that are not an object are a tool error" do
      assert %{"isError" => true, "content" => [%{"text" => text}]} =
               result!("tools/call", %{"name" => "read", "arguments" => "path"})

      assert text =~ "arguments must be an object"
    end

    test "an unknown tool is a tool error" do
      assert %{"isError" => true} =
               result!("tools/call", %{"name" => "no_such_tool", "arguments" => %{}})
    end

    test "a tool that the policy blocks reports the reason" do
      # Outside the workspace and without the opt-in of the other tests, a write is blocked.
      saved = Application.fetch_env(:super_pi, :permissions)
      Application.put_env(:super_pi, :permissions, [])

      on_exit(fn ->
        case saved do
          {:ok, v} -> Application.put_env(:super_pi, :permissions, v)
          :error -> Application.delete_env(:super_pi, :permissions)
        end
      end)

      path = Path.join(System.tmp_dir!(), "mcp_blocked_#{System.unique_integer([:positive])}.txt")
      on_exit(fn -> File.rm(path) end)

      assert %{"isError" => true, "content" => [%{"text" => "Blocked: " <> _}]} =
               result!("tools/call", %{
                 "name" => "write",
                 "arguments" => %{"path" => path, "content" => "x"}
               })

      refute File.exists?(path)
    end

    test "the connection keeps one conversation for its direct tool calls" do
      {:reply, _, state} = rpc(%{}, "tools/call", %{"name" => "ls", "arguments" => %{}})
      assert %{conversation_id: id} = state.tool_session

      {:reply, _, state2} = rpc(state, "tools/call", %{"name" => "ls", "arguments" => %{}})
      assert state2.tool_session.conversation_id == id
    end

    test "harness_task needs a prompt" do
      for args <- [%{}, %{"prompt" => ""}, %{"prompt" => 5}] do
        assert %{
                 "isError" => true,
                 "content" => [%{"text" => "Missing required argument 'prompt'"}]
               } =
                 result!("tools/call", %{"name" => "harness_task", "arguments" => args})
      end
    end

    test "harness_task refuses an unknown harness and lists the known ones" do
      assert %{"isError" => true, "content" => [%{"text" => text}]} =
               result!("tools/call", %{
                 "name" => "harness_task",
                 "arguments" => %{"prompt" => "hi", "harness" => "no-such"}
               })

      assert text =~ ~s(Unknown harness "no-such")
      assert text =~ Harness.default().id()
    end

    test "harness_task refuses a harness that is not a string" do
      assert %{
               "isError" => true,
               "content" => [%{"text" => "Argument 'harness' must be a string"}]
             } =
               result!("tools/call", %{
                 "name" => "harness_task",
                 "arguments" => %{"prompt" => "hi", "harness" => 7}
               })
    end
  end

  describe "resources/list" do
    test "lists the two workspace resources" do
      resources = result!("resources/list")["resources"]

      assert Enum.map(resources, & &1["uri"]) ==
               ["superpi://workspace/context", "superpi://workspace/tools"]

      assert Enum.all?(resources, &(&1["mimeType"] == "application/json"))
    end

    test "adds the transcripts of the conversations of this connection" do
      resources = result!("resources/list", %{}, %{conversations: [7, 3]})["resources"]

      assert Enum.map(resources, & &1["uri"]) |> Enum.drop(2) ==
               ["superpi://conversation/7/transcript", "superpi://conversation/3/transcript"]

      assert Enum.all?(Enum.drop(resources, 2), &(&1["mimeType"] == "application/x-ndjson"))
    end

    test "a cursor is refused" do
      assert %{"code" => -32602, "message" => "Invalid cursor"} =
               error!("resources/list", %{"cursor" => "x"})
    end
  end

  describe "resources/templates/list" do
    test "offers the transcript template" do
      assert [%{"uriTemplate" => "superpi://conversation/{id}/transcript"}] =
               result!("resources/templates/list")["resourceTemplates"]
    end

    test "a cursor is refused" do
      assert %{"code" => -32602} = error!("resources/templates/list", %{"cursor" => "x"})
    end
  end

  describe "resources/read" do
    test "the context resource describes the workspace and the harness" do
      uri = "superpi://workspace/context"

      assert %{"contents" => [%{"uri" => ^uri, "mimeType" => "application/json", "text" => text}]} =
               result!("resources/read", %{"uri" => uri})

      body = Jason.decode!(text)
      assert body["status"] == "ready"
      assert body["harness"] == Harness.default().id()
      assert is_binary(body["working_directory"])
      assert is_list(body["workspace_paths"])
      assert is_list(body["tools"])
    end

    test "the context resource names the harness of the connection" do
      uri = "superpi://workspace/context"
      harness = Harness.list() |> Enum.reject(&(&1 == Harness.default())) |> hd()

      result = result!("resources/read", %{"uri" => uri}, %{harness: harness.id()})
      [%{"text" => text}] = result["contents"]
      assert Jason.decode!(text)["harness"] == harness.id()
    end

    test "the tools resource lists the active tools as JSON" do
      uri = "superpi://workspace/tools"

      assert %{"contents" => [%{"uri" => ^uri, "text" => text}]} =
               result!("resources/read", %{"uri" => uri})

      assert is_list(Jason.decode!(text))
    end

    test "an unknown uri is not found" do
      assert %{"code" => -32002, "message" => "Resource not found: superpi://nope"} =
               error!("resources/read", %{"uri" => "superpi://nope"})
    end

    test "a transcript of a conversation that this connection did not start is not found" do
      assert %{"code" => -32002} =
               error!("resources/read", %{"uri" => "superpi://conversation/999999/transcript"})
    end

    test "a missing or non-string uri is an error" do
      for params <- [%{}, %{"uri" => 5}] do
        assert %{"code" => -32602, "message" => "Missing required parameter 'uri'"} =
                 error!("resources/read", params)
      end
    end

    test "params that are not an object are an error" do
      assert %{"code" => -32602, "message" => msg} = error!("resources/read", "uri")
      assert msg =~ "requires an object"
    end
  end

  describe "prompts/list" do
    test "offers every harness and the plan_architecture alias" do
      prompts = result!("prompts/list")["prompts"]
      names = Enum.map(prompts, & &1["name"])

      for harness <- Harness.list(), do: assert(harness.id() in names)
      assert List.last(names) == "plan_architecture"
    end

    test "each prompt takes a required goal" do
      for prompt <- result!("prompts/list")["prompts"] do
        assert [%{"name" => "goal", "required" => true}] = prompt["arguments"]
      end
    end

    test "a cursor is refused" do
      assert %{"code" => -32602, "message" => "Invalid cursor"} =
               error!("prompts/list", %{"cursor" => "x"})
    end
  end

  describe "prompts/get" do
    test "plan_architecture builds a user message from the goal" do
      result =
        result!("prompts/get", %{
          "name" => "plan_architecture",
          "arguments" => %{"goal" => "add auth"}
        })

      assert result["description"] == "Plan architecture for add auth"

      assert [%{"role" => "user", "content" => %{"type" => "text", "text" => text}}] =
               result["messages"]

      assert text == "Please create an architectural plan for: add auth"
    end

    test "a harness prompt tells the host to call harness_task with that harness" do
      harness = Harness.default()

      result =
        result!("prompts/get", %{
          "name" => harness.id(),
          "arguments" => %{"goal" => "fix the bug"}
        })

      assert result["description"] =~ harness.name()
      assert [%{"content" => %{"text" => text}}] = result["messages"]
      assert text =~ "`harness_task`"
      assert text =~ ~s(harness: "#{harness.id()}")
      assert text =~ "fix the bug"
    end

    test "a harness prompt needs a goal that is not blank" do
      id = Harness.default().id()

      for args <- [nil, %{}, %{"goal" => ""}, %{"goal" => "  "}, %{"goal" => 5}, "goal"] do
        params = if is_nil(args), do: %{"name" => id}, else: %{"name" => id, "arguments" => args}

        assert %{"code" => -32602, "message" => "Missing required argument 'goal'"} =
                 error!("prompts/get", params),
               inspect(args)
      end
    end

    test "an unknown prompt is an error" do
      assert %{"code" => -32602, "message" => "Unknown prompt: no-such"} =
               error!("prompts/get", %{"name" => "no-such", "arguments" => %{"goal" => "x"}})
    end

    test "a name that is not a string is an error" do
      assert %{"code" => -32602, "message" => "Unknown prompt: 42"} =
               error!("prompts/get", %{"name" => 42})
    end

    test "a missing name is an error" do
      assert %{"code" => -32602, "message" => "Missing required parameter 'name'"} =
               error!("prompts/get", %{})
    end
  end

  describe "run_stdio/0" do
    test "answers one JSON object per line and skips blank lines" do
      input =
        Enum.join(
          [
            Jason.encode!(%{"jsonrpc" => "2.0", "id" => 1, "method" => "ping"}),
            "",
            "   ",
            Jason.encode!(%{"jsonrpc" => "2.0", "id" => 2, "method" => "ping"})
          ],
          "\n"
        ) <> "\n"

      output = capture_io(input, fn -> Server.run_stdio() end)
      replies = output |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1)

      assert [%{"id" => 1, "result" => %{}}, %{"id" => 2, "result" => %{}}] = replies
    end

    test "sends nothing for a notification and a parse error for bad input" do
      input =
        Jason.encode!(%{"jsonrpc" => "2.0", "method" => "notifications/initialized"}) <>
          "\nnot json\n"

      output = capture_io(input, fn -> Server.run_stdio() end)

      assert [%{"error" => %{"code" => -32700}}] =
               output |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1)
    end

    test "stops at an exit message and ignores what follows" do
      input =
        Enum.map_join(["exit", "ping"], "\n", fn m ->
          Jason.encode!(%{"jsonrpc" => "2.0", "id" => 1, "method" => m})
        end) <> "\n"

      assert capture_io(input, fn -> Server.run_stdio() end) == ""
    end

    test "keeps the state between messages" do
      input =
        Enum.join(
          [
            Jason.encode!(%{
              "jsonrpc" => "2.0",
              "id" => 1,
              "method" => "initialize",
              "params" => %{"protocolVersion" => "2024-11-05"}
            }),
            Jason.encode!(%{"jsonrpc" => "2.0", "id" => 2, "method" => "ping"})
          ],
          "\n"
        ) <> "\n"

      output = capture_io(input, fn -> Server.run_stdio() end)

      assert [%{"id" => 1}, %{"id" => 2}] =
               output |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1)
    end

    test "reads and writes Unicode when launched with a C locale" do
      paths = Enum.flat_map(:code.get_path(), fn path -> ["-pa", List.to_string(path)] end)

      script = """
      :io.setopts(:standard_io, encoding: :latin1)
      SuperPi.MCP.Server.run_stdio()
      """

      {:ok, process} =
        Exile.Process.start_link(
          [System.find_executable("elixir") | paths ++ ["-e", script]],
          env: [{"LANG", "C"}, {"LC_ALL", "C"}]
        )

      id = "café — Привіт 🌻"
      request = Jason.encode!(%{"jsonrpc" => "2.0", "id" => id, "method" => "ping"})
      :ok = Exile.Process.write(process, request <> "\n")
      :ok = Exile.Process.close_stdin(process)
      output = read_all_exile(process, "")
      assert {:ok, 0} = Exile.Process.await_exit(process)

      assert [reply] = String.split(output, "\n", trim: true)
      assert String.valid?(output)
      assert %{"jsonrpc" => "2.0", "id" => ^id, "result" => %{}} = Jason.decode!(reply)
    end
  end

  defp read_all_exile(process, output) do
    case Exile.Process.read(process) do
      {:ok, data} -> read_all_exile(process, output <> IO.iodata_to_binary(data))
      :eof -> output
    end
  end
end
