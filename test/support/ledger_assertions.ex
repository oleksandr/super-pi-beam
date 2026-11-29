defmodule SuperPi.Testing.LedgerAssertions do
  @moduledoc """
  Assertions on a `SuperPi.Testing.LedgerTool` ledger.

  This module sits in `test/support` because it needs ExUnit, which a release does not contain.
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
