defmodule SuperPi.Plugins.AutoCommitTest do
  use SuperPi.DataCase, async: false

  alias SuperPi.Plugins.AutoCommit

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

  defp summary(text) do
    %{
      last_message: %{"role" => "assistant", "content" => [%{"type" => "text", "text" => text}]},
      conversation_id: 1
    }
  end

  describe "AutoCommit" do
    @describetag :tmp_dir

    test "uses the assistant's last message in the commit subject", %{tmp_dir: _} do
      dir = init_repo!(tmp_dir!("ac_msg"))
      File.write!(Path.join(dir, "feature.txt"), "x\n")

      AutoCommit.after_run(summary("Implemented feature X"), %{
        workspace_root: dir,
        config: [commit_prefix: "[t]"]
      })

      {subject, 0} = git!(dir, ["log", "-1", "--format=%s"])
      assert subject =~ "Implemented feature X", "commit subject was: #{subject}"
    end

    test "does not conclude a merge that has conflicts" do
      dir = init_repo!(tmp_dir!("ac_merge"))
      File.write!(Path.join(dir, "c.txt"), "one\n")
      git!(dir, ["add", "-A"])
      git!(dir, ["commit", "-q", "-m", "c1"])
      git!(dir, ["checkout", "-q", "-b", "other"])
      File.write!(Path.join(dir, "c.txt"), "other side\n")
      git!(dir, ["commit", "-q", "-am", "other change"])
      git!(dir, ["checkout", "-q", "main"])
      File.write!(Path.join(dir, "c.txt"), "main side\n")
      git!(dir, ["commit", "-q", "-am", "main change"])
      {_out, code} = git!(dir, ["merge", "other"])
      assert code != 0, "precondition: merge must conflict"
      assert {_, 0} = git!(dir, ["rev-parse", "-q", "--verify", "MERGE_HEAD"])

      AutoCommit.after_run(summary("done"), %{workspace_root: dir, config: []})

      assert {_, 0} = git!(dir, ["rev-parse", "-q", "--verify", "MERGE_HEAD"]),
             "auto-commit concluded the merge and committed conflict markers"
    end

    test "never commits an unignored .env file" do
      dir = init_repo!(tmp_dir!("ac_env"))
      File.write!(Path.join(dir, ".env"), "API_KEY=secret\n")
      File.write!(Path.join(dir, "code.txt"), "ok\n")

      AutoCommit.after_run(summary("done"), %{workspace_root: dir, config: []})

      {tracked, 0} = git!(dir, ["ls-files"])
      refute ".env" in String.split(tracked, "\n"), "secret file was committed"
    end
  end
end
