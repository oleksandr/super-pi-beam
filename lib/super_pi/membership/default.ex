defmodule SuperPi.Membership.Default do
  @moduledoc "Membership from the Erlang distribution (`Node.list/0`)."

  @behaviour SuperPi.Membership

  @impl true
  def nodes, do: Node.list()

  # Compares names as strings: `owner_node` is stored as a string and must not create atoms.
  @impl true
  def alive?(node) do
    name = to_string(node)
    Enum.any?(nodes(), &(Atom.to_string(&1) == name))
  end
end
