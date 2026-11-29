defmodule SuperPi.ExtensionTest do
  use SuperPi.DataCase, async: false

  alias SuperPi.Extension

  # Implements the behaviour but not `use SuperPi.Extension`; only one hook.
  defmodule OnlyAfterRun do
    @behaviour SuperPi.Extension
    @impl true
    def after_run(_summary, _ctx), do: :accept
  end

  defmodule OnlyOnInput do
    @behaviour SuperPi.Extension
    @impl true
    def on_input(_input, _ctx), do: :continue
  end

  describe "optional extension callbacks" do
    @ctx %{conversation_id: 1}

    test "run_on_input skips a module without on_input" do
      assert {:continue, "x", []} = Extension.run_on_input([OnlyAfterRun], "x", @ctx)
    end

    test "run_before_agent_start skips a module without the hook" do
      assert %{"a" => 1} = Extension.run_before_agent_start([OnlyAfterRun], %{"a" => 1}, @ctx)
    end

    test "run_before_compact skips a module without the hook" do
      assert :default =
               Extension.run_before_compact([OnlyAfterRun], %{entries: [], opts: []}, @ctx)
    end

    test "run_before_request skips a module without the hook" do
      assert %{m: 1} = Extension.run_before_request([OnlyAfterRun], %{m: 1}, @ctx)
    end

    test "run_before_provider_request skips a module without the hook" do
      assert {:ok, %{p: 1}} = Extension.run_before_provider_request([OnlyAfterRun], %{p: 1}, @ctx)
    end

    test "run_after_response skips a module without the hook" do
      assert %{"r" => 1} = Extension.run_after_response([OnlyAfterRun], %{"r" => 1}, @ctx)
    end

    test "run_before_tool skips a module without the hook" do
      assert {:allow, %{}} = Extension.run_before_tool([OnlyAfterRun], "bash", %{}, @ctx)
    end

    test "run_wrap_tool skips a module without the hook" do
      assert %{"out" => 1} =
               Extension.run_wrap_tool(
                 [OnlyAfterRun],
                 "bash",
                 %{},
                 fn _ -> %{"out" => 1} end,
                 @ctx
               )
    end

    test "run_after_tool skips a module without the hook" do
      assert %{"o" => 1} =
               Extension.run_after_tool([OnlyAfterRun], "bash", %{}, %{"o" => 1}, @ctx)
    end

    test "run_after_tools skips a module without the hook" do
      assert :continue = Extension.run_after_tools([OnlyAfterRun], [], @ctx)
    end

    test "run_after_run skips a module without the hook" do
      assert :accept = Extension.run_after_run([OnlyOnInput], %{}, @ctx)
    end

    test "after_tools callback typespec includes :terminate" do
      {:ok, callbacks} = Code.Typespec.fetch_callbacks(Extension)

      {_, [spec | _]} =
        Enum.find(callbacks, fn {{name, arity}, _} -> {name, arity} == {:after_tools, 2} end)

      text = :after_tools |> Code.Typespec.spec_to_quoted(spec) |> Macro.to_string()

      assert text =~ ":terminate", "spec omits :terminate, which the machine handles: #{text}"
    end

    # on_yield/2 is called by the machine when a turn parks: see machine_test.exs (R11).
  end
end
