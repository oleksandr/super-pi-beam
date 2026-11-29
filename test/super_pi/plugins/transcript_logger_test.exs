defmodule SuperPi.Plugins.TranscriptLoggerTest do
  use SuperPi.DataCase, async: false

  alias SuperPi.Durable.Storage
  alias SuperPi.Plugins.TranscriptLogger, as: Brain

  defp tmp_dir!(label, suffix \\ "") do
    dir =
      Path.join(
        System.tmp_dir!(),
        "ws_more_#{label}_#{System.unique_integer([:positive])}#{suffix}"
      )

    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    dir
  end

  defp safe(fun) do
    {:ok, fun.()}
  rescue
    e -> {:raised, e}
  catch
    kind, reason -> {:caught, kind, reason}
  end

  defp conversation!(agent) do
    Storage.create_conversation!(agent: agent)
  end

  describe "plugin_validate" do
    test "an unreadable plugin.json returns an error tuple" do
      dir = tmp_dir!("plugin")
      manifest = Path.join(dir, "plugin.json")
      File.write!(manifest, "{}")
      File.chmod!(manifest, 0o000)
      on_exit(fn -> File.chmod(manifest, 0o644) end)

      result = safe(fn -> Brain.plugin_validate(dir) end)
      assert {:ok, {:error, %{valid: false}}} = result, "got: #{inspect(result)}"
    end

    test "valid JSON that is not an object returns an error tuple" do
      dir = tmp_dir!("plugin")
      File.write!(Path.join(dir, "plugin.json"), "[]")

      result = safe(fn -> Brain.plugin_validate(dir) end)
      assert {:ok, {:error, %{valid: false}}} = result, "got: #{inspect(result)}"
    end
  end

  describe "mcp_list" do
    for {label, servers} <- [
          {"server spec that is not a map", ~s({"mcpServers": {"a": "oops"}})},
          {"null args", ~s({"mcpServers": {"a": {"command": "x", "args": null}}})},
          {"non-list args", ~s({"mcpServers": {"a": {"command": "x", "args": "-y"}}})}
        ] do
      test "does not crash on #{label}" do
        g = tmp_dir!("mcp")
        File.write!(Path.join(g, "mcp_config.json"), unquote(servers))

        result = safe(fn -> Brain.mcp_list(global_config_dir: g) end)
        assert {:ok, list} = result
        assert is_list(list)
      end
    end
  end

  describe "sync_transcript!" do
    test "re-exporting an unchanged conversation yields identical transcripts" do
      conv = Storage.create_conversation!()
      Storage.append_entry!(conv.id, "pi.message", %{"role" => "user", "content" => "hello"})
      app = tmp_dir!("brain")

      first = Brain.sync_transcript!(conv.id, app_data_dir: app)
      first_body = File.read!(first.full_path)
      SuperPi.Testing.Wait.advance_clock()
      second = Brain.sync_transcript!(conv.id, app_data_dir: app)

      assert File.read!(second.full_path) == first_body,
             "created_at is export time, not entry time"
    end

    test "an empty conversation writes an empty transcript, not a lone newline" do
      conv = Storage.create_conversation!()
      res = Brain.sync_transcript!(conv.id, app_data_dir: tmp_dir!("brain"))

      assert File.read!(res.compact_path) == ""
    end
  end

  describe "transcript export" do
    test "truncating a long multibyte step keeps the transcript valid JSON" do
      conv = conversation!(%{})
      # 2000 x 3 bytes: the 4096 byte cut lands inside a character.
      Storage.append_entry!(conv.id, "pi.message", %{
        "role" => "assistant",
        "content" => String.duplicate("日", 2000)
      })

      app_dir = tmp_dir!("brain")
      info = Brain.sync_transcript!(conv.id, app_data_dir: app_dir)

      lines = info.compact_path |> File.read!() |> String.split("\n", trim: true)
      assert Enum.all?(lines, &match?({:ok, _}, Jason.decode(&1)))
    end
  end
end
