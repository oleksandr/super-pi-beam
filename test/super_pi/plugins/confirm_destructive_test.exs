defmodule SuperPi.Plugins.ConfirmDestructiveTest do
  use SuperPi.DataCase, async: false

  alias SuperPi.Plugins.ConfirmDestructive
  alias SuperPi.Harness.Code, as: CodeHarness

  setup do
    SuperPi.Tools.ensure_catalog_ets!()
    :ok
  end

  describe "block message" do
    test "block message does not promise a confirmation step that does not exist" do
      assert {:block, msg} =
               ConfirmDestructive.before_tool("bash", %{"command" => "rm -rf /tmp/x"}, %{
                 config: []
               })

      refute msg =~ ~r/confirmation required/i
    end
  end

  defp autonomous_config(plugin) do
    Enum.find_value(CodeHarness.extensions(), fn
      {^plugin, opts} -> opts
      _ -> nil
    end) || []
  end

  describe "destructive command variants" do
    @destructive_variants [
      "rm -rfv /tmp/x",
      "rm -Rf /tmp/x",
      "rm -r -f /tmp/x",
      "rm --recursive --force /tmp/x",
      "git clean -fdx",
      "git clean -xdf",
      "git push --force origin main",
      "git push -f origin main",
      "find . -delete"
    ]

    for cmd <- @destructive_variants do
      test "blocks `#{cmd}`" do
        assert {:block, _} =
                 ConfirmDestructive.before_tool("bash", %{"command" => unquote(cmd)}, %{
                   config: []
                 })
      end
    end

    test "Code harness config guards every shell tool alias, not only bash" do
      cfg = autonomous_config(ConfirmDestructive)

      for tool <- ~w(sh terminal run_command exec) do
        assert {:block, _} =
                 ConfirmDestructive.before_tool(tool, %{"command" => "rm -rf /tmp/x"}, %{
                   config: cfg
                 }),
               "#{tool} runs rm -rf unguarded under the Code harness config"
      end
    end
  end
end
