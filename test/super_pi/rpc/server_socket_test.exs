defmodule SuperPi.RPC.ServerSocketTest do
  use SuperPi.DataCase, async: false

  alias SuperPi.Durable.Storage
  alias SuperPi.RPC.Server, as: RPC

  describe "RPC robustness" do
    defp connect do
      path = Path.join("/tmp", "rd_#{System.unique_integer([:positive])}.sock")
      {:ok, server} = RPC.start_link(socket_path: path)

      {:ok, sock} =
        :gen_tcp.connect({:local, to_charlist(path)}, 0, [:binary, packet: :line, active: false])

      on_exit(fn ->
        :gen_tcp.close(sock)
        if Process.alive?(server), do: GenServer.stop(server)
        File.rm(path)
      end)

      sock
    end

    defp call(sock, id, method, params) do
      :ok =
        :gen_tcp.send(
          sock,
          Jason.encode!(%{"jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params}) <>
            "\n"
        )

      recv_reply(sock, id)
    end

    defp recv_reply(sock, id) do
      {:ok, line} = :gen_tcp.recv(sock, 0, 10_000)

      case Jason.decode!(line) do
        %{"id" => ^id} = reply -> reply
        _notification -> recv_reply(sock, id)
      end
    end

    test "forking at an entry of another conversation is an error reply, and the connection survives" do
      sock = connect()
      %{"result" => %{"conversation_id" => a}} = call(sock, 1, "session.open", %{})
      %{"result" => %{"conversation_id" => b}} = call(sock, 2, "session.open", %{})
      entry = Storage.append_entry!(b, "pi.message", %{"role" => "user", "content" => "x"})

      assert %{"error" => %{"code" => -32602}} =
               call(sock, 3, "session.fork", %{"conversation_id" => a, "at_entry_id" => entry.id})

      assert %{"error" => %{"code" => -32602}} =
               call(sock, 4, "session.fork", %{"conversation_id" => a, "at_entry_id" => 999_999})

      assert %{"result" => _} = call(sock, 5, "session.open", %{})
    end

    test "a client connection runs under the server's supervisor and ends with the server" do
      path = Path.join("/tmp", "rd_#{System.unique_integer([:positive])}.sock")
      {:ok, server} = RPC.start_link(socket_path: path)
      on_exit(fn -> File.rm(path) end)

      {:ok, sock} =
        :gen_tcp.connect({:local, to_charlist(path)}, 0, [:binary, packet: :line, active: false])

      assert %{"result" => _} = call(sock, 1, "session.open", %{})

      %{client_supervisor: sup} = :sys.get_state(server)
      assert [client] = Task.Supervisor.children(sup)
      ref = Process.monitor(client)

      GenServer.stop(server)
      assert_receive {:DOWN, ^ref, :process, ^client, _}, 5_000
      :gen_tcp.close(sock)
    end

    test "opening a conversation that does not exist is an error reply" do
      sock = connect()

      assert %{"error" => %{"code" => -32004}} =
               call(sock, 1, "session.open", %{"conversation_id" => 888_888})

      assert %{"result" => _} = call(sock, 2, "session.open", %{})
    end

    test "a turn on a watched conversation emits at most K=2 session.event frames before an ack" do
      sock = connect()
      %{"result" => %{"conversation_id" => conv}} = call(sock, 1, "session.open", %{})
      call(sock, 2, "session.watch", %{"conversation_id" => conv})

      for i <- 1..3,
          do:
            call(sock, 10 + i, "session.submit", %{"conversation_id" => conv, "text" => "hi #{i}"})

      frames =
        Stream.repeatedly(fn -> :gen_tcp.recv(sock, 0, 500) end)
        |> Enum.take_while(&match?({:ok, _}, &1))
        |> Enum.map(fn {:ok, l} -> Jason.decode!(l) end)

      events = Enum.filter(frames, &(&1["method"] == "session.event"))
      assert length(events) <= 2, "#{length(events)} session.event frames without an ack"
    end
  end

  describe "RPC socket path" do
    test "a regular file at the socket path is not deleted" do
      path = Path.join(System.tmp_dir!(), "rd_notsock_#{System.unique_integer([:positive])}")
      File.write!(path, "precious")
      on_exit(fn -> File.rm(path) end)

      Process.flag(:trap_exit, true)
      assert {:error, _} = RPC.start_link(socket_path: path)
      assert File.read!(path) == "precious"
    end

    test "the socket is private to the owner and replaces an old socket" do
      path = Path.join("/tmp", "rd_#{System.unique_integer([:positive])}.sock")
      {:ok, first} = RPC.start_link(socket_path: path)
      Process.unlink(first)
      Process.exit(first, :kill)
      SuperPi.Testing.Wait.await_down(first)

      {:ok, second} = RPC.start_link(socket_path: path)
      assert File.stat!(path).mode |> Bitwise.band(0o777) == 0o600
      GenServer.stop(second)
      File.rm(path)
    end
  end
end
