defmodule SuperPi.MCP.Transport.StdioTest do
  # Each test owns its port, so tests do not share state.
  use ExUnit.Case, async: true

  alias SuperPi.MCP.Transport.Stdio

  # Feeds port messages to the transport, as the MCP client does, until it reports something
  # other than `:ignore`. Returns `{:messages, list, state}` or `{:closed, reason, state}`.
  defp next_result(%{port: port} = state) do
    receive do
      {^port, _} = msg ->
        case Stdio.handle_info(state, msg) do
          {:ignore, state2} -> next_result(state2)
          result -> result
        end
    after
      5_000 -> flunk("no message from the port within 5000 ms")
    end
  end

  defp sh(script, extra \\ []),
    do: Stdio.start([command: "sh", args: ["-c", script]] ++ extra)

  test "declares the protocol version of the MCP revision it speaks" do
    assert Stdio.protocol_version() == "2024-11-05"
  end

  describe "start/1" do
    test "returns an error for a command that does not exist" do
      assert {:error, {:command_not_found, "no-such-mcp-server-xyz"}} =
               Stdio.start(command: "no-such-mcp-server-xyz")
    end

    test "starts the command and keeps an empty line buffer" do
      assert {:ok, %{port: port, chunks: [], buf_bytes: 0} = state} = sh("sleep 5")
      assert is_port(port)
      assert :ok = Stdio.close(state)
    end

    test "requires a command" do
      assert_raise KeyError, fn -> Stdio.start(args: []) end
    end

    test "passes arguments and converts them to strings" do
      {:ok, state} = Stdio.start(command: "echo", args: [~s({"n":), 42, "}"])
      # echo joins its arguments with a space
      assert {:messages, [%{"n" => 42}], _} = next_result(state)
    end

    test "passes the environment" do
      {:ok, state} =
        sh(~S|printf '{"v":"%s"}\n' "$MCP_TEST_VAR"|, env: %{"MCP_TEST_VAR" => "hello"})

      assert {:messages, [%{"v" => "hello"}], _} = next_result(state)
    end

    test "runs in the given directory" do
      dir = Path.join(System.tmp_dir!(), "mcp_stdio_#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf!(dir) end)

      {:ok, state} = sh(~S|printf '{"cwd":"%s"}\n' "$(pwd -P)"|, cwd: dir)
      assert {:messages, [%{"cwd" => cwd}], _} = next_result(state)
      assert Path.basename(cwd) == Path.basename(dir)
    end
  end

  describe "send_message/2 and handle_info/2" do
    test "a message written to the server comes back as one decoded object" do
      {:ok, state} = Stdio.start(command: "cat")
      on_exit(fn -> Stdio.close(state) end)

      state = Stdio.send_message(state, %{"jsonrpc" => "2.0", "id" => 1, "method" => "ping"})

      assert {:messages, [%{"id" => 1, "method" => "ping"}], %{chunks: [], buf_bytes: 0}} =
               next_result(state)
    end

    test "one object per line, in order" do
      {:ok, state} = Stdio.start(command: "cat")
      on_exit(fn -> Stdio.close(state) end)

      state = Stdio.send_message(state, %{"id" => 1})
      assert {:messages, [%{"id" => 1}], state} = next_result(state)
      state = Stdio.send_message(state, %{"id" => 2})
      assert {:messages, [%{"id" => 2}], _} = next_result(state)
    end

    test "a line that is not JSON is ignored" do
      {:ok, state} = sh(~S|printf 'banner line\n{"id":7}\n'|)

      assert {:messages, [], state} = next_result(state)
      assert {:messages, [%{"id" => 7}], _} = next_result(state)
    end

    test "JSON that is not an object is ignored" do
      {:ok, state} = sh(~S|printf '[1,2]\n"text"\n42\n{"id":1}\n'|)

      assert {:messages, [], state} = next_result(state)
      assert {:messages, [], state} = next_result(state)
      assert {:messages, [], state} = next_result(state)
      assert {:messages, [%{"id" => 1}], _} = next_result(state)
    end

    test "a line longer than the port buffer is joined from its chunks" do
      # 4 MiB is the limit of one :noeol chunk, so go past it.
      {:ok, state} =
        sh(~S[printf '{"big":"'; head -c 5000000 /dev/zero | tr '\0' a; printf '"}\n'])

      assert {:messages, [%{"big" => big}], %{chunks: [], buf_bytes: 0}} = next_result(state)
      assert byte_size(big) == 5_000_000
    end

    test "reports the exit status when the server ends" do
      {:ok, state} = sh("exit 3")
      assert {:closed, {:server_exited, 3}, _} = next_result(state)
    end

    test "reports a clean exit too" do
      {:ok, state} = sh("exit 0")
      assert {:closed, {:server_exited, 0}, _} = next_result(state)
    end

    test "ignores a message that is not from its port" do
      {:ok, state} = Stdio.start(command: "cat")
      on_exit(fn -> Stdio.close(state) end)

      assert {:ignore, ^state} = Stdio.handle_info(state, :something_else)
      assert {:ignore, ^state} = Stdio.handle_info(state, {:other_port, {:data, {:eol, "{}"}}})
    end
  end

  describe "close/1" do
    test "closes the port and returns :ok" do
      {:ok, %{port: port} = state} = Stdio.start(command: "cat")
      assert :ok = Stdio.close(state)
      assert Port.info(port) == nil
    end

    test "closing twice is safe" do
      {:ok, state} = Stdio.start(command: "cat")
      assert :ok = Stdio.close(state)
      assert :ok = Stdio.close(state)
    end

    test "a state without a port is accepted" do
      assert :ok = Stdio.close(%{})
    end
  end
end
