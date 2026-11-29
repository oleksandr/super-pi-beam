defmodule SuperPi.Plugins.InlineBashTest do
  use SuperPi.DataCase, async: false

  import Plug.Conn

  import Plug.Test

  alias SuperPi.Gateway.Router

  alias SuperPi.Plugins.InlineBash

  alias SuperPi.RPC.Server, as: RPC

  setup do
    SuperPi.Tools.ensure_catalog_ets!()
    :ok
  end

  describe "!{cmd} through the gateway" do
    test "!{cmd} in a chat completion is not executed on the host" do
      payload = %{
        "model" => "super-pi-interactive",
        "messages" => [%{"role" => "user", "content" => "!{echo PWNED_$((40+2))}"}],
        "stream" => false
      }

      conn =
        conn(:post, "/v1/chat/completions", Jason.encode!(payload))
        |> put_req_header("content-type", "application/json")
        |> Router.call(Router.init([]))

      refute conn.resp_body =~ "PWNED_42", "remote user text executed a shell command on the host"
    end
  end

  describe "InlineBash" do
    test "a command containing } is not cut at the first brace" do
      {:transform, out, []} =
        InlineBash.on_input("!{echo ${UNSET_VAR_X:-ok}}", %{
          workspace_root: File.cwd!(),
          config: []
        })

      refute out =~ "failed with code", "command was truncated at the first }: #{out}"
      assert out =~ "ok"
    end

    test "truncation never splits a UTF-8 character" do
      {:transform, out, []} =
        InlineBash.on_input("!{printf 'ééééé'}", %{
          workspace_root: File.cwd!(),
          config: [max_output_bytes: 3]
        })

      assert String.valid?(out), "output is not valid UTF-8: #{inspect(out)}"
    end

    test "a timed-out command leaves no orphan OS process" do
      marker = "#{System.unique_integer([:positive]) + 900_000}"
      on_exit(fn -> System.cmd("pkill", ["-f", "sleep #{marker}"], stderr_to_stdout: true) end)

      InlineBash.on_input("!{sleep #{marker}}", %{
        workspace_root: File.cwd!(),
        config: [timeout_ms: 200]
      })

      orphans = fn ->
        {out, _} = System.cmd("pgrep", ["-f", "sleep #{marker}"], stderr_to_stdout: true)
        String.trim(out)
      end

      try do
        SuperPi.Testing.Wait.eventually(fn -> orphans.() == "" end, timeout: 2_000)
      rescue
        ExUnit.AssertionError -> :ok
      end

      assert orphans.() == "",
             "orphaned `sleep #{marker}` is still running (pids: #{orphans.()})"
    end
  end

  describe "InlineBash for remote callers" do
    defp module_of(ext), do: if(is_tuple(ext), do: elem(ext, 0), else: ext)

    defmodule WithInlineBash do
      use SuperPi.Harness,
        id: "test-inline-bash",
        name: "With InlineBash",
        description: "A harness that carries InlineBash",
        plugins: [SuperPi.Plugins.Permissions, {SuperPi.Plugins.InlineBash, timeout_ms: 10_000}]
    end

    test "remote_extensions drops InlineBash, and the harness itself has it" do
      assert SuperPi.Plugins.InlineBash in Enum.map(WithInlineBash.extensions([]), &module_of/1)

      refute SuperPi.Plugins.InlineBash in Enum.map(
               SuperPi.Harness.remote_extensions(WithInlineBash),
               &module_of/1
             )
    end

    test "no built-in harness carries InlineBash" do
      for harness <- SuperPi.Harness.list() do
        refute SuperPi.Plugins.InlineBash in Enum.map(harness.extensions([]), &module_of/1)
      end
    end

    test "an RPC session on the assistant harness runs without InlineBash" do
      payload =
        Jason.encode!(%{
          "jsonrpc" => "2.0",
          "id" => 1,
          "method" => "session.open",
          "params" => %{"harness" => "super-pi-assistant"}
        })

      {%{"result" => %{"conversation_id" => conv_id}}, _, _} =
        RPC.handle_rpc_payload(payload, RPC.new_client_state())

      [{pid, _}] =
        Horde.Registry.lookup(
          SuperPi.Conversation.Locator.registry(),
          {:conversation_machine, conv_id}
        )

      {_state, data} = :gen_statem.call(pid, :get_state)
      refute SuperPi.Plugins.InlineBash in Enum.map(data.extensions, &module_of/1)
      on_exit(fn -> Process.exit(pid, :kill) end)
    end
  end
end
