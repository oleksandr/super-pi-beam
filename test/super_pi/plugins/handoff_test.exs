defmodule SuperPi.Plugins.HandoffTest do
  use SuperPi.DataCase, async: false

  alias SuperPi.Durable.Doc

  alias SuperPi.Durable.Storage

  alias SuperPi.Plugins.Handoff

  alias SuperPi.Auth

  setup do
    SuperPi.Tools.ensure_catalog_ets!()
    :ok
  end

  describe "child session model" do
    test "child session inherits the parent's model" do
      parent = Storage.create_conversation!(agent: %{"model" => "parent-model"})

      res =
        Handoff.wrap_tool("handoff", %{"goal" => "g", "summary" => "s"}, fn _ -> %{} end, %{
          conversation_id: parent.id
        })

      child_id = res["structured_output"]["child_conversation_id"]

      agent = Doc.snapshot("conversation", child_id, "pi.agent")

      assert agent["model"] == "parent-model",
             "child pi.agent has no parent model: #{inspect(Map.keys(agent))}"
    end
  end

  describe "handoff child inheritance" do
    test "inherits the parent's mode, workspace and settings, and the parent's owner" do
      settings = %{"permissions" => %{"deny" => ["command(curl)"]}}

      parent =
        Storage.create_conversation!(
          agent: %{
            "model" => "m",
            "executionMode" => "plan",
            "workspacePaths" => ["/srv/ws"],
            "settingsOverride" => settings
          }
        )

      Auth.claim!(parent.id, "alice")

      res =
        Handoff.wrap_tool("handoff", %{"goal" => "g", "summary" => "s"}, fn _ -> %{} end, %{
          conversation_id: parent.id
        })

      child_id = res["structured_output"]["child_conversation_id"]
      agent = Doc.snapshot("conversation", child_id, "pi.agent")

      assert agent["executionMode"] == "plan"
      assert agent["workspacePaths"] == ["/srv/ws"]
      assert agent["settingsOverride"] == settings
      assert agent["dangerouslySkipPermissions"] == false
      assert Auth.owner(child_id) == "alice"
    end

    test "a parent without a mode gives a child in accept-edits, never auto" do
      parent = Storage.create_conversation!(agent: %{})

      res =
        Handoff.wrap_tool("handoff", %{"goal" => "g", "summary" => "s"}, fn _ -> %{} end, %{
          conversation_id: parent.id
        })

      agent =
        Doc.snapshot(
          "conversation",
          res["structured_output"]["child_conversation_id"],
          "pi.agent"
        )

      assert agent["executionMode"] == "accept-edits"
    end
  end
end
