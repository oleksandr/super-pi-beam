defmodule SuperPi.MCP.ManagerTest do
  use SuperPi.DataCase, async: false

  alias SuperPi.Durable.Storage
  alias SuperPi.MCP.Manager

  @script Path.expand("../../support/fake_mcp_server.exs", __DIR__)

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

  describe "launching a server that never answers" do
    setup do
      Manager.create_tables()
      Manager.stop_all()
      on_exit(&Manager.stop_all/0)
      dir = Path.join(System.tmp_dir!(), "rd_mcp_#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf(dir) end)
      %{dir: dir}
    end

    test "a server that never answers is stopped, with its OS process", %{dir: dir} do
      marker = "marker-#{System.unique_integer([:positive])}"
      put_env(:mcp_startup_timeout_ms, 600)

      File.write!(
        Path.join(dir, "mcp_config.json"),
        Jason.encode!(%{
          "mcpServers" => %{
            "stuck" => %{
              "command" => "elixir",
              "args" => [@script, marker],
              "env" => %{"FAKE_MCP_MODE" => "hang"}
            }
          }
        })
      )

      assert [%{status: {:error, :timeout}}] = Manager.ensure_started(global_config_dir: dir)
      assert DynamicSupervisor.which_children(SuperPi.MCPClientSupervisor) == []

      survivors =
        try do
          SuperPi.Testing.Wait.eventually(
            fn -> match?({_, 1}, System.cmd("pgrep", ["-f", marker])) end,
            interval: 100,
            timeout: 2_000
          )

          :gone
        rescue
          ExUnit.AssertionError -> :alive
        end

      assert survivors == :gone, "the stuck server's OS process is still running"
    end

    test "two callers launch one server", %{dir: dir} do
      File.write!(
        Path.join(dir, "mcp_config.json"),
        Jason.encode!(%{
          "mcpServers" => %{"fake" => %{"command" => "elixir", "args" => [@script]}}
        })
      )

      results =
        1..4
        |> Task.async_stream(fn _ -> Manager.ensure_started(global_config_dir: dir) end,
          timeout: 30_000
        )
        |> Enum.flat_map(fn {:ok, r} -> r end)

      assert Enum.count(results, &(&1.status == :started)) == 1
      assert length(DynamicSupervisor.which_children(SuperPi.MCPClientSupervisor)) == 1
    end
  end

  describe "machine start with a slow MCP server" do
    test "a slow MCP server does not delay the machine start" do
      dir = Path.join(System.tmp_dir!(), "rd_slow_#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf(dir) end)

      File.write!(
        Path.join(dir, "mcp_config.json"),
        Jason.encode!(%{
          "mcpServers" => %{
            "stuck" => %{
              "command" => "elixir",
              "args" => [@script],
              "env" => %{"FAKE_MCP_MODE" => "hang"}
            }
          }
        })
      )

      put_env(:mcp_clients, true)
      put_env(:mcp_startup_timeout_ms, 3_000)
      on_exit(&Manager.stop_all/0)

      conv = Storage.create_conversation!(agent: %{"globalConfigDir" => dir})

      {micros, {:ok, pid}} =
        :timer.tc(fn ->
          spec = %{
            id: {:rd, conv.id},
            start:
              {SuperPi.Conversation.Machine, :start_link,
               [[conversation_id: conv.id, extensions: []]]},
            restart: :temporary
          }

          Horde.DynamicSupervisor.start_child(SuperPi.MachineSupervisor, spec)
        end)

      # The server would hold the start for its 3 s timeout if the start waited for it.
      assert div(micros, 1000) < 2_000, "starting the machine took #{div(micros, 1000)} ms"
      on_exit(fn -> if Process.alive?(pid), do: Process.exit(pid, :kill) end)
    end
  end
end
