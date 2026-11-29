defmodule SuperPi.Harness.PlannerTest do
  # Distinct property of the Planner harness: it cannot write. The session starts in `auto`, the
  # most permissive start mode, and the harness ceiling and loadout still hold.
  use SuperPi.Testing.HarnessCase, harness: SuperPi.Harness.Planner, mode: "auto"

  alias SuperPi.Harness.Planner

  test "write, edit and bash are denied and change nothing" do
    path = Path.join(workspace(), "a.txt")

    script_llm([
      [
        tool_call("write", %{"path" => path, "content" => "x"}),
        tool_call("edit", %{"path" => path, "old_string" => "a", "new_string" => "b"}),
        tool_call("bash", %{"command" => "touch #{path}"})
      ],
      text("I cannot change files.")
    ])

    {:ok, turn} = submit("create a.txt")

    for tool <- ["write", "edit", "bash"], do: assert_denied(turn, tool)
    refute_tool_called(turn, "write")
    refute File.exists?(path)
    assert commands() == []
    assert turn.status == :completed
    assert_transcript_wellformed(turn)
  end

  test "the model is offered read tools only" do
    script_llm([text("ok")])
    {:ok, _turn} = submit("plan it")

    [request] = llm_requests()

    assert request.tools |> Enum.map(& &1["name"]) |> Enum.sort() ==
             ~w(find grep ls read tool_search)
  end

  test "a read inside the workspace works, and asks nobody" do
    path = Path.join(workspace(), "notes.md")
    File.write!(path, "# notes")
    script_llm([tool_call("read", %{"path" => path}), text("read it")])

    {:ok, turn} = submit("read the notes")

    assert_tool_called(turn, "read", %{"path" => path})
    refute_permission_prompt(turn)
    assert_transcript_wellformed(turn)
  end

  test "the ceiling is plan, whatever the start mode" do
    defaults = Planner.agent_defaults(mode: "auto", workspace_paths: [workspace()])

    assert defaults["maxExecutionMode"] == "plan"
    assert Planner.capabilities()["maxMode"] == "plan"
    assert Planner.capabilities()["tools"] == %{"only" => ~w(read grep find ls tool_search)}
  end
end
