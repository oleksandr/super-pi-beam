defmodule SuperPi.Plugins.JevRouterTest do
  use SuperPi.DataCase, async: false

  alias SuperPi.Plugins.JevRouter

  setup do
    SuperPi.Tools.ensure_catalog_ets!()
    :ok
  end

  describe "model override without a Gemini key" do
    test "does not override the selected model when no Gemini key is configured" do
      refute SuperPi.AI.GeminiClient.configured?(), "precondition: no Gemini configured in test"

      derived = %{model: "claude-sonnet-4-5", messages: []}
      {:ok, out} = JevRouter.before_request(derived, %{})

      assert out.model == "claude-sonnet-4-5", "model forced to #{out.model}"
    end
  end
end
