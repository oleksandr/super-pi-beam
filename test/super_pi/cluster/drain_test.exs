defmodule SuperPi.Cluster.DrainTest do
  @moduledoc """
  `SIGTERM` of the node that owns a turn (REQ-CLU-07). The application drains before it stops
  (`SuperPi.Application.prep_stop/1`, `SuperPi.Drain`): it stops accepting new work and waits for
  its running turns. The accepted turn finishes on the node that owns it. It is not interrupted,
  not run a second time, and not handed to another node.

  The node ends with its ledger, so the once-only check reads the history (one tool call, one
  tool result) and the `attempt` of the task (0: no second run).
  """
  use SuperPi.ClusterFaultCase

  test "SIGTERM: the node drains, finishes the accepted turn, and then stops", ctx do
    peers = start_cluster!(ctx, 3, env: [drain_on_stop: true, drain_timeout_ms: 60_000])
    turn = begin_turn!(ctx, peers, "drain-turn")
    [x | _] = turn.others

    # The fault: the OS asks the node to stop. The first model call is held by the gate.
    :ok = Support.terminate(turn.owner)

    wait_until(
      fn -> :erpc.call(turn.owner.node, SuperPi.Drain, :accepting?, [], 5_000) == false end,
      30_000,
      "the owner to stop accepting work"
    )

    # The node is still up, and the turn is still its own.
    assert Support.os_alive?(turn.owner)

    assert %{status: "running", attempt: 0, owner_node: owner_node} =
             on(x, :generation_task, [turn.id])

    assert owner_node == Atom.to_string(turn.owner.node)

    # Let the model answer. The drain ends when the turn is done, and then the node stops.
    Support.set_gate(turn.owner, true)

    wait_until(
      fn -> match?(%{status: "completed"}, on(x, :generation_task, [turn.id])) end,
      90_000,
      "the accepted turn to complete"
    )

    wait_until(fn -> not Support.os_alive?(turn.owner) end, 60_000, "the drained node to stop")

    assert on(x, :generation_task, [turn.id]).attempt == 0
    assert_receive {:turn, "drain-turn", {:ok, _}}, 5_000
    assert_ran_once!(turn, turn.others, ledger: false)
  end
end
