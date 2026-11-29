defmodule SampleHarness.TriageTest do
  use SuperPi.Testing.HarnessCase, harness: SampleHarness.Triage

  test "triage adds a todo and asks nobody" do
    script_llm([tool_call("todo", %{"action" => "add", "text" => "x"}), text("done")])
    {:ok, turn} = submit("triage #12")
    assert_tool_called(turn, "todo", %{"text" => "x"})
    refute_permission_prompt(turn)
    assert_transcript_wellformed(turn)
  end
end
