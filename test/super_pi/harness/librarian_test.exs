defmodule SuperPi.Harness.LibrarianTest do
  # Distinct property of the Librarian harness: it runs with no human present (a schedule starts
  # it) and remembers across conversations. Nobody can answer a question or approve a command, so
  # the loadout has no tool that needs a person, and a call that would need one is denied.
  use SuperPi.Testing.HarnessCase, harness: SuperPi.Harness.Librarian

  alias SuperPi.Harness.Librarian

  @needs_a_human ~w(bash ask_question switch_mode)

  test "the model is offered memory and schedule tools, and no tool that needs a person" do
    script_llm([text("hello")])
    {:ok, _turn} = submit("hi")

    [request] = llm_requests()
    names = Enum.map(request.tools, & &1["name"])

    for tool <- ~w(memory_write memory_search memory_read memory_link schedule_create),
        do: assert(tool in names)

    assert names -- @needs_a_human == names
  end

  test "a command is denied, nobody is asked, and the turn still ends" do
    script_llm([tool_call("bash", %{"command" => "ls"}), text("went on without it")])

    {:ok, turn} = submit("tidy up")

    assert_denied(turn, "bash", "permissions.allow")
    refute_permission_prompt(turn)
    assert turn.status == :completed
    assert_transcript_wellformed(turn)
  end

  test "a note outlives the machine that wrote it" do
    script_llm([
      tool_call("memory_write", %{
        "title" => "Release cadence",
        "body" => "Releases ship on the first Tuesday.",
        "slug" => "release-cadence"
      }),
      text("saved")
    ])

    {:ok, written} = submit("remember the release cadence")
    assert_tool_called(written, "memory_write", %{"slug" => "release-cadence"})

    kill_machine()
    restart_machine()

    script_llm([tool_call("memory_search", %{"query" => "Tuesday"}), text("found")])
    {:ok, searched} = submit("when do releases ship?")

    result =
      Enum.find(
        searched.events,
        &(&1["type"] == "tool_completed" and &1["name"] == "memory_search")
      )

    assert result["is_error"] == false
    assert result["output"] =~ "release-cadence"
    assert_transcript_wellformed(searched)
  end

  test "it declares knowledge paths, no shell, and no profile switch" do
    capabilities = Librarian.capabilities()

    assert capabilities["workspace"] == "local"
    assert capabilities["tools"] == %{"except" => ["bash"]}
    assert "scheduler" in capabilities["plugins"]
    assert "memory" in capabilities["plugins"]
    refute "profiles" in capabilities["plugins"]
  end
end
