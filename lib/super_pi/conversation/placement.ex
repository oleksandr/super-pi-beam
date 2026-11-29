defmodule SuperPi.Conversation.Placement do
  @moduledoc """
  Horde distribution strategy for the machine supervisor: a conversation always goes to the same
  node, whoever starts it and with whatever options.

  `Horde.UniformDistribution` hashes the whole child spec without its id, so two callers that
  start the same conversation with different machine options (the gateway and a subagent job, say)
  can pick different nodes. The registry replica of a node lags a few hundred milliseconds behind
  the others, so a second `Locator.ensure_started/3` in that window starts a second machine. The
  registry then kills one of them, possibly in the middle of a turn. Hashing the conversation id
  makes every caller pick the same node. That node's own registry holds the first machine, so the
  second start returns `:already_started`.

  The choice is rendezvous (highest random weight) hashing over the alive members: stable for a
  fixed member set, and a membership change moves only the conversations of the node that left or
  joined.
  """

  @behaviour Horde.DistributionStrategy

  @impl Horde.DistributionStrategy
  def choose_node(child_spec, members) do
    case Enum.filter(members, &match?(%{status: :alive}, &1)) do
      [] ->
        {:error, :no_alive_nodes}

      alive ->
        key = key(child_spec)

        {:ok,
         Enum.max_by(alive, fn member -> {:erlang.phash2({key, member.name}), member.name} end)}
    end
  end

  @impl Horde.DistributionStrategy
  def has_quorum?(_members), do: true

  # The conversation id of a machine spec (see `Locator`). Another spec falls back to its hash
  # without the id, as `Horde.UniformDistribution` does.
  defp key(%{start: {_module, _fun, [opts | _]}} = spec) when is_list(opts) do
    case Keyword.fetch(opts, :conversation_id) do
      {:ok, id} -> {:conversation, id}
      :error -> {:spec, :erlang.phash2(Map.drop(spec, [:id]))}
    end
  end

  defp key(spec), do: {:spec, :erlang.phash2(Map.drop(spec, [:id]))}
end
