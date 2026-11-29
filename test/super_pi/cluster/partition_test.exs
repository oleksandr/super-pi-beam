defmodule SuperPi.Cluster.PartitionTest do
  @moduledoc """
  A network partition during a turn (R1, T15). Three peers run the whole application against one
  PostgreSQL. A partition cuts only the Erlang distribution: the database stays reachable from
  every node, as in a split of the cluster network that leaves the database up.

  The turn takes two model calls (`SuperPi.ClusterSupport.Script`). The scenario holds the first
  call of the owner in flight, cuts the owner from the other two peers, lets the other side take
  the turn over, and then lets the stale owner's model call return. The ledger tool counts how
  often the side effect of the turn ran.

      make test-cluster-faults
  """
  use SuperPi.ClusterFaultCase

  test "baseline: with no fault the turn runs once on one machine", ctx do
    peers = start_cluster!(ctx, 3)
    turn = begin_turn!(ctx, peers, "baseline-partition")

    for peer <- peers, do: Support.set_gate(peer, true)

    wait_until(
      fn -> match?(%{status: "completed"}, on(turn.owner, :generation_task, [turn.id])) end,
      90_000,
      "the turn to complete"
    )

    assert_receive {:turn, "baseline-partition", {:ok, _}}, 5_000
    assert_ran_once!(turn, peers)
    assert on(turn.owner, :generation_task, [turn.id]).attempt == 0
    assert Support.fenced(turn.owner) == %{}
  end

  test "a partition during a turn: one runner, the stale owner is fenced, the key is applied once",
       ctx do
    peers = start_cluster!(ctx, 3)
    turn = begin_turn!(ctx, peers, "partition-turn")
    [x, y] = turn.others

    # The fault: the owner can reach the database but neither peer.
    Support.partition(turn.owner, x)
    Support.partition(turn.owner, y)
    assert Support.visible_nodes(turn.owner) == []
    assert Support.visible_nodes(x) == [y.node]

    # The majority side takes the turn over. The task is `running` with `attempt` 1 there.
    new_pid = takeover!(turn, [x, y], turn.owner.node)
    taker = Enum.find([x, y], &(&1.node == node(new_pid)))
    assert taker, "the new machine is not on a peer of the majority side"

    # The majority side finishes the turn while the owner's model call is still in flight.
    Support.set_gate(taker, true)

    wait_until(
      fn -> match?(%{status: "completed"}, on(taker, :generation_task, [turn.id])) end,
      90_000,
      "the turn to complete on the majority side"
    )

    assert Support.ledger_count([x, y], turn.key) == 1

    # The stale owner's model call returns now. Its machine holds an old lease token, so its
    # first write is refused and the machine ends. The fence counter proves that this happened.
    entries_before = on(taker, :history, [turn.id])
    Support.set_gate(turn.owner, true)

    wait_until(
      fn -> Map.values(Support.fenced(turn.owner)) |> Enum.sum() >= 1 end,
      60_000,
      "the stale owner to be fenced"
    )

    Support.heal()
    Support.connect_all(peers)

    wait_until(
      fn -> Enum.all?(peers, &(length(Support.registry_members(&1)) == 3)) end,
      30_000,
      "Horde members to join again"
    )

    # After the heal nothing else writes: not the stale owner, not a second machine.
    SuperPi.Testing.Wait.stays(
      fn -> on(taker, :history, [turn.id]) == entries_before end,
      window: 3_000,
      interval: 200,
      message: "the history to stay as the majority side left it"
    )

    assert_ran_once!(turn, peers)
    assert on(taker, :generation_task, [turn.id]).attempt == 1
  end
end
