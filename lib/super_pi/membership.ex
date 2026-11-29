defmodule SuperPi.Membership do
  @moduledoc """
  Seam for cluster membership: which other nodes this node can currently see.

  The implementation is the module in `config :super_pi, :membership` (default
  `SuperPi.Membership.Default`, backed by `Node.list/0`). Tests replace it with
  `SuperPi.Testing.Membership` to simulate joins and partitions.
  """

  @doc "Other nodes visible to this node. Never includes the local node."
  @callback nodes() :: [node()]

  @doc "True when `node` (an atom or its string name) is in `nodes/0`."
  @callback alive?(node() | String.t()) :: boolean()

  @doc "Other visible nodes, from the configured implementation."
  @spec nodes() :: [node()]
  def nodes, do: impl().nodes()

  @doc "True when `node` is visible, from the configured implementation."
  @spec alive?(node() | String.t()) :: boolean()
  def alive?(node), do: impl().alive?(node)

  @doc "The configured implementation module."
  @spec impl() :: module()
  def impl, do: Application.get_env(:super_pi, :membership, SuperPi.Membership.Default)
end
