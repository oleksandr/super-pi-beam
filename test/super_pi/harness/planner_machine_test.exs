defmodule SuperPi.Harness.PlannerMachineTest do
  use SuperPi.DataCase, async: false

  alias SuperPi.Conversation.Machine
  alias SuperPi.Durable.Storage
  alias SuperPi.Extension
  alias SuperPi.Harness
  alias SuperPi.TestSupport.Faults

  setup do
    Process.flag(:trap_exit, true)
    :ok
  end

  describe "Planner is read-only by loadout, mode and confinement" do
    setup do
      conv = Storage.create_conversation!(agent: Harness.Planner.agent_defaults())
      {:ok, ctx: %{conversation_id: conv.id}}
    end

    test "Planner.extensions/0 blocks bash", %{ctx: ctx} do
      assert {:block, _} =
               Extension.run_before_tool(
                 Harness.Planner.extensions(),
                 "bash",
                 %{"command" => "ls"},
                 ctx
               )
    end

    test "Planner.extensions/0 blocks write", %{ctx: ctx} do
      assert {:block, _} =
               Extension.run_before_tool(
                 Harness.Planner.extensions(),
                 "write",
                 %{"path" => "x", "content" => "y"},
                 ctx
               )
    end

    test "Planner confines reads to the workspace and hides secrets", %{ctx: ctx} do
      exts = Harness.Planner.extensions()

      assert {:block, _} =
               Extension.run_before_tool(exts, "read", %{"path" => "/etc/passwd"}, ctx)

      assert {:block, _} = Extension.run_before_tool(exts, "read", %{"path" => ".env"}, ctx)
    end

    test "the loadout has no mutating tool, and the ceiling is plan" do
      defaults = Harness.Planner.agent_defaults()

      assert Enum.map(defaults["tools"], & &1["name"]) --
               ["read", "grep", "find", "ls", "tool_search"] == []

      assert defaults["executionMode"] == "plan"
      assert defaults["maxExecutionMode"] == "plan"
    end

    test "a machine run with Planner extensions does not execute a model-requested write" do
      conv = Storage.create_conversation!(agent: Harness.Planner.agent_defaults())
      test_pid = self()

      executor = fn name, _args, _ctx ->
        send(test_pid, {:executed, name})
        %{"output" => "ok", "details" => %{}}
      end

      {:ok, pid} =
        Machine.start_link(
          conversation_id: conv.id,
          extensions: Harness.Planner.extensions(),
          llm_responder:
            Faults.tool_then_text_responder(
              "write",
              %{"path" => "/tmp/x", "content" => "y"},
              "done"
            ),
          tool_executor: executor
        )

      _ = Machine.submit(pid, "write a file", timeout: 3_000)

      refute_received {:executed, "write"}, "read-only Planner executed the write tool"
    end
  end
end
