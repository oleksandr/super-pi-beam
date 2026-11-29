defmodule SuperPi.BuiltinToolsTest do
  use ExUnit.Case, async: true

  alias SuperPi.BuiltinTools

  describe "effects/1" do
    test "a name and its aliases give the same effects" do
      for {names, effects} <- [
            {~w(read read_file grep search_files find find_files ls list_dir list_directory),
             ["read"]},
            {~w(write write_file edit edit_file), ["fs_write"]},
            {~w(bash sh terminal run_command exec), ["exec"]}
          ],
          name <- names do
        assert BuiltinTools.effects(name) == effects, "effects of #{name}"
      end
    end

    test "the artifact tools split into reads and a state write" do
      assert BuiltinTools.effects("artifact_put") == ["state_write"]
      assert BuiltinTools.effects("artifact_get") == ["read"]
      assert BuiltinTools.effects("artifact_list") == ["read"]
    end

    test "an unknown name has no effects" do
      assert BuiltinTools.effects("my_plugin_tool") == nil
      assert BuiltinTools.effects("") == nil
    end

    test "names are case-sensitive" do
      assert BuiltinTools.effects("Bash") == nil
    end
  end

  describe "builtin?/1" do
    test "is true exactly when effects/1 knows the name" do
      assert BuiltinTools.builtin?("bash")
      assert BuiltinTools.builtin?("tool_search")
      refute BuiltinTools.builtin?("delegate_subagent")
      refute BuiltinTools.builtin?("")
    end
  end
end
