defmodule SuperPi.Plugins.SlashCommandsTest do
  use SuperPi.DataCase, async: false

  alias SuperPi.Durable.Doc
  alias SuperPi.Durable.Storage
  alias SuperPi.Plugins.SlashCommands

  defp conversation!(agent), do: Storage.create_conversation!(agent: agent)

  describe "SlashCommands" do
    setup do
      conv = conversation!(%{"executionMode" => "auto"})
      %{conv: conv}
    end

    defp mode(conv), do: Doc.snapshot("conversation", conv.id, "pi.agent")["executionMode"]

    test "/mode with an unknown value is rejected, not stored", %{conv: conv} do
      _ = SlashCommands.on_input("/mode foo", %{conversation_id: conv.id})
      assert mode(conv) == "auto", "stored executionMode #{inspect(mode(conv))}"
    end

    test "/plan selects read-only permission mode", %{conv: conv} do
      _ = SlashCommands.on_input("/plan do it", %{conversation_id: conv.id})
      assert mode(conv) == "plan"
    end

    test "/goal enables goal verification", %{conv: conv} do
      _ = SlashCommands.on_input("/goal ship it", %{conversation_id: conv.id})
      agent = Doc.snapshot("conversation", conv.id, "pi.agent")

      assert agent["goal"] || agent["goalVerification"],
             "no goal state recorded: #{inspect(agent)}"
    end
  end
end
