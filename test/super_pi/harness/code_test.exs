defmodule SuperPi.Harness.CodeTest do
  # Distinct property of the Code harness: edits are reversible. A checkpoint (`git stash create`
  # and `git stash store`) comes before every call that can change the repository.
  use SuperPi.Testing.HarnessCase,
    harness: SuperPi.Harness.Code,
    agent: fn agent ->
      {:ok, build} = SuperPi.Plugins.Profiles.select(agent, "build")
      build
    end

  alias SuperPi.Harness.Code

  @checkpoint ["git", "stash", "create"]

  defp write_call(name),
    do: tool_call("write", %{"path" => Path.join(workspace(), name), "content" => "x"})

  test "a write takes a checkpoint of the repository before it changes the file" do
    test = self()
    path = Path.join(workspace(), "a.txt")

    script_command(@checkpoint, fn _argv, _opts ->
      send(test, {:file_exists_at_checkpoint, File.exists?(path)})
      {:ok, %{exit: 0, out: "abc123\n"}}
    end)

    script_llm([write_call("a.txt"), text("done")])
    {:ok, turn} = submit("write a file")

    assert_received {:file_exists_at_checkpoint, false}
    assert File.read!(path) == "x"

    assert commands() == [
             @checkpoint,
             ["git", "stash", "store", "-m", "SuperPi Checkpoint", "abc123"]
           ]

    assert_tool_called(turn, "write", %{"content" => "x"})
    refute_permission_prompt(turn)
    assert_transcript_wellformed(turn)
  end

  test "a clean repository stores no checkpoint" do
    script_command(@checkpoint, {:ok, %{exit: 0, out: "\n"}})
    script_llm([write_call("a.txt"), text("done")])
    {:ok, turn} = submit("write a file")

    assert turn.status == :completed
    assert commands() == [@checkpoint]
  end

  test "a read takes no checkpoint" do
    File.write!(Path.join(workspace(), "r.txt"), "hello")
    script_llm([tool_call("read", %{"path" => Path.join(workspace(), "r.txt")}), text("done")])
    {:ok, turn} = submit("read a file")

    assert_tool_called(turn, "read")
    assert commands() == []
  end

  test "a failing git does not stop the edit" do
    script_command(@checkpoint, {:error, :enoent})
    script_llm([write_call("a.txt"), text("done")])
    {:ok, turn} = submit("write a file")

    assert turn.status == :completed
    assert File.read!(Path.join(workspace(), "a.txt")) == "x"
  end

  test "a new session starts in the read-only ask profile and may rise to auto" do
    defaults = Code.agent_defaults(workspace_paths: [workspace()])

    assert defaults["profile"] == "ask"
    assert defaults["executionMode"] == "plan"
    assert defaults["maxExecutionMode"] == "auto"
  end
end
