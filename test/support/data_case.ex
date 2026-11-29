defmodule SuperPi.DataCase do
  use ExUnit.CaseTemplate

  using do
    quote do
      alias SuperPi.Repo
      import Ecto
      import Ecto.Changeset
      import Ecto.Query
      import SuperPi.DataCase
    end
  end

  setup tags do
    SuperPi.DataCase.setup_sandbox(tags)
    :ok
  end

  @doc "See `SuperPi.Testing.Sandbox.await_quiet/0`."
  defdelegate await_quiet, to: SuperPi.Testing.Sandbox

  @doc "See `SuperPi.Testing.Sandbox.stop_leaked_machines/0`."
  defdelegate stop_leaked_machines, to: SuperPi.Testing.Sandbox

  @doc """
  Checks out the sandbox for the test and registers its cleanup. A test tagged `:invariants`
  also checks the durable invariants when it ends (see `SuperPi.Testing.Invariants`).
  """
  def setup_sandbox(tags) do
    SuperPi.Testing.Sandbox.checkout!(
      shared: not tags[:async],
      invariants: SuperPi.Testing.Invariants.enabled?(tags)
    )
  end
end
