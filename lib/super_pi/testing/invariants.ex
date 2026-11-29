# Compiled only for tests, or when the host app sets `config :super_pi, :testing, true`.
if Mix.env() == :test or Application.compile_env(:super_pi, :testing, false) do
  defmodule SuperPi.Testing.Invariants do
    @moduledoc """
    Asserts the durable invariants (`SuperPi.Durable.Invariants`) in a test.

    It calls ExUnit, so it works only where ExUnit is available (tests).

    A test opts in to a check at its end with `@tag :invariants` (or `@moduletag :invariants`)
    when it uses `SuperPi.DataCase` or `SuperPi.Testing.HarnessCase`. `@tag invariants: false`
    opts out. `SUPER_PI_INVARIANTS=all` checks every such test, for one-off audits of the whole
    suite.
    """

    alias SuperPi.Durable.Invariants

    @doc """
    Raises `ExUnit.AssertionError` that lists every violation, or returns `:ok` for a sound
    state. Options are those of `SuperPi.Durable.Invariants.check/1`.
    """
    @spec assert_invariants!(keyword()) :: :ok
    def assert_invariants!(opts \\ []) do
      case Invariants.check(opts) do
        [] ->
          :ok

        violations ->
          raise ExUnit.AssertionError,
            message:
              "#{length(violations)} durable invariant violations:\n" <>
                Invariants.format(violations)
      end
    end

    @doc """
    Whether a test with `tags` runs the check at its end: the `:invariants` tag decides, and
    `SUPER_PI_INVARIANTS=all` turns it on for an untagged test.
    """
    @spec enabled?(map()) :: boolean()
    def enabled?(tags) do
      case Map.get(tags, :invariants) do
        nil -> System.get_env("SUPER_PI_INVARIANTS") == "all"
        value -> value == true
      end
    end
  end
end
