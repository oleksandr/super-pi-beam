defmodule SuperPi.Testing.Contracts.TransportContractTest do
  @moduledoc """
  One scripted conversation through every interface. A transport that cannot show a capability
  declares it, and its test is skipped with the reason. `STRICT=1` turns a skip into a failure.
  """
  use ExUnit.Case, async: true

  alias SuperPi.Testing.Contracts.Transport
  alias SuperPi.Testing.Contracts.Transport.{ACP, AGUI, Gateway, MCP, RPC}

  @adapters [Gateway, RPC, ACP, AGUI, MCP]

  test "every adapter declares every capability, and a missing one has a reason" do
    for adapter <- @adapters do
      declared = adapter.capabilities()
      assert Enum.sort(Map.keys(declared)) == Enum.sort(Transport.capabilities())

      for {capability, status} <- declared do
        valid? =
          status == :supported or
            match?({:unsupported, reason} when is_binary(reason) and reason != "", status)

        assert valid?, "#{adapter.id()} #{capability}: #{inspect(status)}"
      end
    end
  end

  defmodule Forgetful do
    @moduledoc false
    # Answers every prompt with a wrong text, shows no chunks and keeps no history.
    @behaviour SuperPi.Testing.Contracts.Transport

    def id, do: "forgetful"
    def capabilities, do: %{}
    def open(_opts), do: :session
    def prompt(session, _text, _opts), do: {%{text: "nope", chunks: [], tools: []}, session}
    def close(_session), do: :ok
  end

  test "the checks fail for a transport that answers wrongly, streams nothing and forgets" do
    for {capability, pattern} <- [
          prompt: ~r/forgetful prompt: expected "The answer is 42", got "nope"/,
          tool_call: ~r/forgetful tool_call: expected \[\{"read"/,
          streaming: ~r/forgetful streaming: expected text chunk events/,
          tool_events: ~r/forgetful tool_events: expected \["read"\], got \[\]/,
          session_continuity: ~r/forgetful session_continuity: expected "The answer is 42"/
        ] do
      assert_raise ExUnit.AssertionError, pattern, fn ->
        Transport.check(capability, Forgetful, :session)
      end
    end
  end

  # `defmodule` cannot see the loop variable, so the modules are created from quoted code.
  for adapter <- @adapters do
    Module.create(
      Module.concat(__MODULE__, adapter),
      quote do
        use SuperPi.Testing.Contracts.Transport, adapter: unquote(adapter)
      end,
      Macro.Env.location(__ENV__)
    )
  end
end
