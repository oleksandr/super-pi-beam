defmodule SuperPi.Plugins.ProtectedPathsTest do
  use SuperPi.DataCase, async: false

  alias SuperPi.Harness.Code, as: CodeHarness
  alias SuperPi.Plugins.ProtectedPaths

  defp autonomous_config(plugin) do
    Enum.find_value(CodeHarness.extensions(), fn
      {^plugin, opts} -> opts
      _ -> nil
    end) || []
  end

  defp tmp_dir!(label) do
    dir = Path.join(System.tmp_dir!(), "sp_#{label}_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    dir
  end

  describe "protected path variants" do
    test "Code harness config still guards the write_file/read_file/edit_file aliases" do
      cfg = autonomous_config(ProtectedPaths)

      for tool <- ~w(write_file read_file edit_file) do
        assert {:block, _} = ProtectedPaths.before_tool(tool, %{"path" => ".env"}, %{config: cfg}),
               "#{tool} on .env is allowed under the Code harness config"
      end
    end

    @read_style_bypasses [
      {"grep on .env", "grep", %{"path" => ".env", "pattern" => "KEY"}},
      {"search_files on .env", "search_files", %{"path" => ".env"}},
      {"ls on .git/", "ls", %{"dir" => ".git/"}},
      {"find on .git/", "find", %{"dir" => ".git/", "pattern" => "*"}},
      {"bash cat .env", "bash", %{"command" => "cat .env"}},
      {"bash redirect into .env", "bash", %{"command" => "echo X=1 > .env"}}
    ]

    for {label, tool, args} <- @read_style_bypasses do
      test "blocks #{label}" do
        assert {:block, _} =
                 ProtectedPaths.before_tool(unquote(tool), unquote(Macro.escape(args)), %{
                   config: []
                 })
      end
    end

    @missing_patterns [
      ".ssh/id_ed25519",
      ".npmrc",
      ".netrc",
      "tls/server.key",
      ".aws/config",
      ".git"
    ]

    for path <- @missing_patterns do
      test "protects #{path}" do
        assert {:block, _} =
                 ProtectedPaths.before_tool("write", %{"path" => unquote(path)}, %{config: []})
      end
    end

    for path <- [".ENV", "Config/.Env", "ID_RSA"] do
      test "protects case variant #{path} (case-insensitive file systems)" do
        assert {:block, _} =
                 ProtectedPaths.before_tool("write", %{"path" => unquote(path)}, %{config: []})
      end
    end

    test "protects a symlink that points at a protected file" do
      dir = tmp_dir!("symlink")
      File.write!(Path.join(dir, ".env"), "SECRET=1\n")
      File.ln_s!(Path.join(dir, ".env"), Path.join(dir, "innocent.txt"))

      assert {:block, _} =
               ProtectedPaths.before_tool("read", %{"path" => Path.join(dir, "innocent.txt")}, %{
                 config: []
               })
    end
  end
end
