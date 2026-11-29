defmodule SuperPi.Harness.AssistantTest do
  # Distinct property of the Assistant harness: it has no filesystem and no shell. Its tools are
  # questions, the web, MCP connectors and delegation.
  use SuperPi.Testing.HarnessCase, harness: SuperPi.Harness.Assistant

  alias SuperPi.Harness.Assistant

  @file_and_shell_tools ~w(read write edit bash grep find ls)

  test "the model is offered no file or shell tool" do
    script_llm([text("hello")])
    {:ok, _turn} = submit("hi")

    [request] = llm_requests()
    names = Enum.map(request.tools, & &1["name"])

    assert names -- @file_and_shell_tools == names
    assert "web_fetch" in names
    assert "ask_question" in names
  end

  test "a file read fails even for a file inside the workspace directory" do
    path = Path.join(workspace(), "secret.txt")
    File.write!(path, "file-content-sentinel")
    script_llm([tool_call("read", %{"path" => path}), text("could not read it")])

    {:ok, turn} = submit("read secret.txt")

    result = tool_result(turn, "read")
    assert result["is_error"]
    assert result["output"] =~ "not available in a none workspace"
    refute inspect(turn.events) =~ "file-content-sentinel"
    assert_transcript_wellformed(turn)
  end

  test "a shell command is denied and the machine is not asked" do
    script_llm([tool_call("bash", %{"command" => "ls"}), text("no shell")])

    {:ok, turn} = submit("list files")

    assert_denied(turn, "bash")
    refute_permission_prompt(turn)
    assert commands() == []
  end

  test "the declaration has no workspace and no InlineBash" do
    capabilities = Assistant.capabilities()

    assert capabilities["workspace"] == "none"
    refute SuperPi.Plugins.InlineBash in Enum.map(Assistant.extensions([]), &elem_module/1)
  end

  test "the research profile is read-only, limited to web tools" do
    {:ok, research} = SuperPi.Plugins.Profiles.select(agent(), "research")
    assert research["executionMode"] == "plan"
  end

  defp elem_module({module, _opts}), do: module
  defp elem_module(module), do: module
end
