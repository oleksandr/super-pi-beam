defmodule SuperPi.HarnessTest do
  use SuperPi.DataCase, async: true

  alias SuperPi.Harness
  alias SuperPi.Testing.Config, as: TestConfig

  defmodule ExtraHarness do
    @behaviour SuperPi.Harness
    def id, do: "test-extra-harness"
    def name, do: "Extra"
    def description, do: "extra"
    def extensions(_opts \\ []), do: []
    def agent_defaults(_opts \\ []), do: %{}
  end

  describe "harness registry" do
    setup do
      TestConfig.put(:extra_harnesses, [ExtraHarness])
    end

    test "resolve/1 finds an extra harness by id" do
      assert Harness.resolve("test-extra-harness") == ExtraHarness
    end

    test "harness?/1 recognises an extra harness id" do
      assert Harness.harness?("test-extra-harness")
    end

    test "resolve/1 accepts a plain (non-Elixir.-prefixed) module name string" do
      assert Harness.resolve("SuperPi.Harness.Planner") == SuperPi.Harness.Planner
    end

    test "agent_defaults/1 honours opts[:model]" do
      assert %{"model" => "custom-model"} =
               SuperPi.Harness.Code.agent_defaults(model: "custom-model")

      assert %{"model" => "custom-model"} =
               SuperPi.Harness.Assistant.agent_defaults(model: "custom-model")
    end

    test "the model comes from config :super_pi, :default_model, not from the harness" do
      TestConfig.put(:default_model, "claude-sonnet-5-5")

      for harness <- [Harness.Code, Harness.Assistant, Harness.Librarian, Harness.Planner] do
        assert harness.agent_defaults()["model"] == "claude-sonnet-5-5"
      end
    end

    test "@callback extensions typespec admits {module, opts} tuples" do
      {:ok, callbacks} = Code.Typespec.fetch_callbacks(Harness)

      {_, [spec | _]} =
        Enum.find(callbacks, fn {{name, arity}, _} -> {name, arity} == {:extensions, 1} end)

      text = :extensions |> Code.Typespec.spec_to_quoted(spec) |> Macro.to_string()

      assert Enum.any?(SuperPi.Harness.Code.extensions(), &is_tuple/1)
      assert text =~ "{", "typespec is list(module()) but harnesses return tuples: #{text}"
    end
  end
end
