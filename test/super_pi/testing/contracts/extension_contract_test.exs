defmodule SuperPi.Testing.Contracts.ExtensionContractTest do
  @moduledoc """
  Runs `SuperPi.Testing.Contracts.Extension` against every plugin in `lib/super_pi/plugins/`.
  A new plugin module must be added to `@plugins`. The last test fails when a module in that
  directory is missing from the list.
  """
  use ExUnit.Case, async: true

  alias SuperPi.Plugins

  @plugins [
    Plugins.Approvals,
    Plugins.AutoCommit,
    Plugins.ConfirmDestructive,
    Plugins.CustomCompaction,
    Plugins.GitCheckpoint,
    Plugins.Handoff,
    Plugins.Hooks,
    Plugins.InlineBash,
    Plugins.JevRouter,
    Plugins.Memory,
    Plugins.Permissions,
    Plugins.Profiles,
    Plugins.PromptCustomizer,
    Plugins.ProtectedPaths,
    Plugins.Questionnaire,
    Plugins.Rules,
    Plugins.Scheduler,
    Plugins.Skills,
    Plugins.SlashCommands,
    Plugins.StructuredOutput,
    Plugins.Subagent,
    Plugins.Todo,
    Plugins.TranscriptLogger,
    Plugins.Web
  ]

  test "every plugin module is covered by the contract" do
    on_disk =
      "lib/super_pi/plugins/*.ex"
      |> Path.wildcard()
      |> Enum.map(&(&1 |> Path.basename(".ex") |> Macro.camelize()))
      |> Enum.sort()

    covered = @plugins |> Enum.map(&(&1 |> Module.split() |> List.last())) |> Enum.sort()
    assert on_disk == covered
  end

  # `defmodule` cannot see the loop variable, so the modules are created from quoted code.
  defmodule Broken do
    use SuperPi.Extension

    def on_input(_input, _ctx), do: raise("boom")
    def after_run(_summary, _ctx), do: :bogus
    def before_tool(_name, _args, _ctx), do: :ok
    def before_compact(_req, _ctx), do: throw(:thrown)
  end

  test "the contract rejects a raise, a throw and a value outside the callback type" do
    alias SuperPi.Testing.Contracts.Extension, as: Contract

    assert_raise ExUnit.AssertionError, ~r/Broken.on_input\/2 raised/, fn ->
      Contract.assert_contract(Broken, :on_input, ["text", %{}])
    end

    assert_raise ExUnit.AssertionError, ~r/after_run\/2 returned :bogus/, fn ->
      Contract.assert_contract(Broken, :after_run, [%{}, %{}])
    end

    assert_raise ExUnit.AssertionError, ~r/before_tool\/3 returned :ok/, fn ->
      Contract.assert_contract(Broken, :before_tool, ["read", %{}, %{}])
    end

    assert_raise ExUnit.AssertionError, ~r/before_compact\/2 throw/, fn ->
      Contract.assert_contract(Broken, :before_compact, [%{}, %{}])
    end

    assert :ok = Contract.assert_contract(Broken, :on_yield, [%{}, %{}])
  end

  # Profiles needs its declared profiles, as a harness gives them.
  @profiles {Plugins.Profiles,
             profiles: [%{id: "quick", prompt: "Answer briefly."}], discover: false}

  for plugin <- @plugins do
    extension = if plugin == Plugins.Profiles, do: @profiles, else: plugin

    Module.create(
      Module.concat(__MODULE__, plugin),
      quote do
        use SuperPi.Testing.Contracts.Extension, extension: unquote(Macro.escape(extension))
      end,
      Macro.Env.location(__ENV__)
    )
  end
end
