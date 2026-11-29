defmodule SuperPi.WorkflowCompatTest do
  @moduledoc "`SuperPi.Workflow`, the compatibility API over `SuperPi.Plugins.Profiles`."
  use ExUnit.Case, async: true

  alias SuperPi.Harness.Code
  alias SuperPi.Plugins.{Permissions, Profiles}
  alias SuperPi.Workflow

  defp agent(extra \\ %{}), do: Map.merge(Code.agent_defaults([]), extra)

  describe "permission/1 and valid?/1" do
    test "each workflow maps to a permission mode" do
      assert Workflow.permission("ask") == "plan"
      assert Workflow.permission("plan") == "plan"
      assert Workflow.permission("build") == "accept-edits"
    end

    test "anything else has no permission mode and is not valid" do
      for other <- ["auto", "accept-edits", "", "Build", nil, 5] do
        assert Workflow.permission(other) == nil, inspect(other)
        refute Workflow.valid?(other), inspect(other)
      end
    end

    test "valid? is true for the three workflows" do
      for mode <- ~w(ask plan build), do: assert(Workflow.valid?(mode))
    end
  end

  describe "delegation to Profiles" do
    test "supported?/1 is true for a harness with profiles and false without" do
      assert Workflow.supported?(agent())
      refute Workflow.supported?(%{})
      assert Workflow.supported?(agent()) == Profiles.supported?(agent())
    end

    test "available/1 lists the profiles the agent may use" do
      ids = agent() |> Workflow.available() |> Enum.map(& &1["id"])
      assert ids == agent() |> Profiles.available() |> Enum.map(& &1["id"])
      assert Enum.all?(~w(ask plan build), &(&1 in ids))
    end

    test "available/1 drops a profile above the ceiling of the agent" do
      ids = agent(%{"maxExecutionMode" => "plan"}) |> Workflow.available() |> Enum.map(& &1["id"])
      assert "ask" in ids
      refute "build" in ids
    end

    test "select/2 picks a profile by id and answers with the changed agent" do
      assert {:ok, selected} = Workflow.select(agent(), "plan")
      assert selected["profile"] == "plan"
      assert selected["executionMode"] == "plan"
      assert Workflow.select(agent(), "plan") == Profiles.select(agent(), "plan")
    end

    test "select/2 refuses a profile that does not exist" do
      assert {:error, message} = Workflow.select(agent(), "no-such-profile")
      assert is_binary(message)
    end

    test "select/2 refuses an agent without profiles" do
      assert {:error, message} = Workflow.select(%{}, "plan")
      assert is_binary(message)
    end

    test "offered_tools/2 gives the same tools as the permission layer" do
      tools = [%{"name" => "read"}, %{"name" => "write"}, %{"name" => "bash"}]
      a = agent(%{"executionMode" => "plan"})
      assert Workflow.offered_tools(tools, a) == Permissions.offered_tools(tools, a)
    end
  end

  describe "for_acp/1" do
    test "limits the agent to the remote ceiling" do
      ceiling = Permissions.remote_mode("auto")
      capped = Workflow.for_acp(agent(%{"maxExecutionMode" => "auto"}))
      assert capped["maxExecutionMode"] == ceiling
    end

    test "keeps a lower ceiling that the agent already has" do
      assert Workflow.for_acp(agent(%{"maxExecutionMode" => "plan"}))["maxExecutionMode"] ==
               "plan"
    end
  end

  describe "check_tool/2" do
    test "allows a read tool in plan mode" do
      assert Workflow.check_tool("read", agent(%{"executionMode" => "plan"})) == :allow
    end

    test "blocks a mutating tool in plan mode with a reason" do
      assert {:block, reason} = Workflow.check_tool("write", agent(%{"executionMode" => "plan"}))
      assert is_binary(reason)
    end

    test "agrees with the permission layer" do
      a = agent(%{"executionMode" => "plan"})

      for tool <- ~w(read write edit bash grep) do
        assert Workflow.check_tool(tool, a) == Permissions.tool_available(tool, a), tool
      end
    end
  end
end
