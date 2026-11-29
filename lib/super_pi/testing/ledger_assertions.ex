# Compiled only for tests, or when the host app sets `config :super_pi, :testing, true`.
if Mix.env() == :test or Application.compile_env(:super_pi, :testing, false) do
  defmodule SuperPi.Testing.LedgerAssertions do
    @moduledoc """
    Assertions on a `SuperPi.Testing.LedgerTool` ledger.

    It calls ExUnit, so it works only where ExUnit is available (tests).
    """

    alias SuperPi.Testing.LedgerTool

    @doc """
    Fails unless `key` was applied exactly once. The failure message lists every record, so a
    double application shows the conversation and the tool call of each one.
    """
    @spec assert_applied_once(LedgerTool.ledger(), String.t()) :: :ok
    def assert_applied_once(ledger, key) do
      case LedgerTool.applied(ledger, key) do
        [_one] ->
          :ok

        records ->
          ExUnit.Assertions.flunk(
            "expected key #{inspect(key)} to be applied once, applied #{length(records)} times: " <>
              inspect(records)
          )
      end
    end
  end
end
