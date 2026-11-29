defmodule SuperPi.Harness.DSLTest do
  use ExUnit.Case, async: false

  alias SuperPi.Plugins

  defmodule Minimal do
    use SuperPi.Harness, id: "dsl-minimal", name: "Minimal", description: "A bare harness"
  end

  defmodule Direct do
    # The built-in harnesses `use` the DSL module itself, to stay out of a compile-time cycle.
    use SuperPi.Harness.DSL,
      id: "dsl-direct",
      name: "Direct",
      description: "Uses the DSL module",
      plugins: [SuperPi.Plugins.Todo]
  end

  defmodule Reading do
    use SuperPi.Harness,
      id: "dsl-reading",
      name: "Reading",
      description: "Reads config on each call",
      prompt: Application.get_env(:super_pi, :dsl_test_prompt, "default prompt"),
      plugins: [SuperPi.Plugins.Todo]
  end

  defmodule Overriding do
    use SuperPi.Harness,
      id: "dsl-overriding",
      name: "Original",
      description: "Overrides callbacks",
      plugins: [SuperPi.Plugins.Todo]

    def name, do: "Overridden"
    def extensions(opts), do: [{SuperPi.Plugins.Todo, passed: opts}]
    def capabilities, do: %{"id" => id(), "custom" => true}
  end

  defmodule NoId do
    use SuperPi.Harness, name: "No id", description: "Has no id"
  end

  describe "the generated callbacks" do
    test "answer from the declaration" do
      assert Minimal.id() == "dsl-minimal"
      assert Minimal.name() == "Minimal"
      assert Minimal.description() == "A bare harness"
      assert Keyword.fetch!(Minimal.__harness__(), :id) == "dsl-minimal"
    end

    test "make the module a SuperPi.Harness" do
      for module <- [Minimal, Direct, Overriding] do
        assert SuperPi.Harness in Keyword.fetch!(module.module_info(:attributes), :behaviour)
        assert SuperPi.Harness.harness?(module)
      end
    end

    test "use SuperPi.Harness and use SuperPi.Harness.DSL give the same functions" do
      assert Enum.sort(Minimal.__info__(:functions)) == Enum.sort(Direct.__info__(:functions))
    end

    test "a declaration without :id raises when the id is read" do
      assert_raise KeyError, ~r/key :id not found/, fn -> NoId.id() end
    end
  end

  describe "extensions/1" do
    test "resolves the declared plugins, and none for a harness without plugins" do
      assert Direct.extensions([]) == [Plugins.Todo]
      assert Minimal.extensions([]) == []
    end

    test "adds :extra_plugins after the declared ones, and drops a duplicate" do
      assert Direct.extensions(extra_plugins: [Plugins.Permissions]) ==
               [Plugins.Todo, Plugins.Permissions]

      assert Direct.extensions(extra_plugins: [Plugins.Todo]) == [Plugins.Todo]
    end

    test "can be called without an argument" do
      assert Direct.extensions() == Direct.extensions([])
    end
  end

  describe "options are read on each call" do
    setup do
      on_exit(fn -> Application.delete_env(:super_pi, :dsl_test_prompt) end)
    end

    test "a change of application config shows in the next agent_defaults/1" do
      assert [%{"id" => "core", "content" => "default prompt"}] =
               Reading.agent_defaults()["systemSections"]

      Application.put_env(:super_pi, :dsl_test_prompt, "changed prompt")

      assert [%{"id" => "core", "content" => "changed prompt"}] =
               Reading.agent_defaults()["systemSections"]
    end
  end

  describe "overriding" do
    test "replaces a callback, and the others stay generated" do
      assert Overriding.name() == "Overridden"
      assert Overriding.id() == "dsl-overriding"
      assert Overriding.description() == "Overrides callbacks"
    end

    test "extensions/1 and capabilities/0 can be replaced" do
      assert Overriding.extensions(a: 1) == [{Plugins.Todo, passed: [a: 1]}]
      assert Overriding.capabilities() == %{"id" => "dsl-overriding", "custom" => true}
      assert SuperPi.Harness.capabilities(Overriding)["custom"]
    end
  end

  describe "SuperPi.Harness.capabilities/1" do
    test "builds a summary for a module that has no capabilities/0" do
      defmodule Bare do
        @behaviour SuperPi.Harness
        def id, do: "bare"
        def name, do: "Bare"
        def description, do: "Plain behaviour, no DSL"
        def extensions(_opts), do: []
        def agent_defaults(_opts), do: %{}
      end

      assert SuperPi.Harness.capabilities(Bare) ==
               %{"id" => "bare", "name" => "Bare", "description" => "Plain behaviour, no DSL"}
    end

    test "uses the generated one for a DSL harness" do
      capabilities = SuperPi.Harness.capabilities(Direct)

      assert capabilities["id"] == "dsl-direct"
      assert capabilities["plugins"] == ["todo"]
    end
  end
end
