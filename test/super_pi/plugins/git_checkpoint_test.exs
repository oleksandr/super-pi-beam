defmodule SuperPi.Plugins.GitCheckpointTest do
  use SuperPi.DataCase, async: false

  alias SuperPi.Plugins.GitCheckpoint

  defp tmp_dir!(label) do
    dir = Path.join(System.tmp_dir!(), "sp_#{label}_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    dir
  end

  defp git!(dir, args) do
    {out, code} = System.cmd("git", args, cd: dir, stderr_to_stdout: true)
    {String.trim(out), code}
  end

  defp init_repo!(dir) do
    git!(dir, ["init", "-q", "-b", "main"])
    git!(dir, ["config", "user.email", "t@example.com"])
    git!(dir, ["config", "user.name", "Test"])
    git!(dir, ["config", "commit.gpgsign", "false"])
    File.write!(Path.join(dir, "base.txt"), "base\n")
    git!(dir, ["add", "-A"])
    git!(dir, ["commit", "-q", "-m", "base"])
    dir
  end

  describe "GitCheckpoint" do
    test "keeps the checkpoint reachable so a rollback is possible" do
      dir = init_repo!(tmp_dir!("gc"))
      File.write!(Path.join(dir, "base.txt"), "modified by user\n")

      GitCheckpoint.before_tool("write", %{"path" => "base.txt"}, %{
        workspace_root: dir,
        conversation_id: 1
      })

      {refs, 0} = git!(dir, ["for-each-ref", "--format=%(refname)"])
      {stashes, 0} = git!(dir, ["stash", "list"])

      checkpoint_refs =
        refs
        |> String.split("\n", trim: true)
        |> Enum.reject(&String.starts_with?(&1, "refs/heads/"))

      assert checkpoint_refs != [] or stashes != "",
             "`git stash create` output was only logged; the dangling commit is garbage-collected"
    end
  end
end
