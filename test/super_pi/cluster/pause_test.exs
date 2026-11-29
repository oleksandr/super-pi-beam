defmodule SuperPi.Cluster.PauseTest do
  @moduledoc """
  `SIGSTOP` of the node that owns a turn, for longer than the task lease (R1, T15). The node
  keeps its state and runs nothing: no heartbeat, no model reply. The other nodes see it go after
  the kernel tick time (8 s), start the machine again and finish the turn. When the node resumes,
  its machine still believes that it owns the turn. It must write nothing, and the tool must not
  run a second time.

  The lease is 3 s (`task_lease_ms`), so the pause is longer than the lease. The test measures
  the pause on the real clock and asserts it. Two cases:

    * The resumed node cannot rejoin (`ClusterSupport.partition/3` before `SIGCONT`). Only the
      lease can stop its machine: the heartbeat finds the lease gone and the machine exits with
      `:fenced`. The fence counter proves it.
    * The resumed node rejoins at once. Horde then sees two machines of one conversation and
      ends one of them. The stale one is gone, and it wrote nothing before it ended.
  """
  use SuperPi.ClusterFaultCase

  @lease_ms 3_000

  for blocked? <- [true, false] do
    @blocked? blocked?
    suffix = if blocked?, do: "cannot rejoin: the lease fences it", else: "rejoins: it is ended"

    test "a node that is paused beyond the lease, when it resumes and #{suffix}", ctx do
      # No flusher tick: a node that freezes inside a flush transaction keeps the global sequence
      # row and blocks every writer (see `hung_writer_test.exs`, a known bug). This test is about the
      # lease, so the freeze must not land in a transaction.
      peers =
        start_cluster!(ctx, 3,
          env: [task_lease_ms: @lease_ms, deferred_flush_interval_ms: 3_600_000]
        )

      turn = begin_turn!(ctx, peers, "pause-turn-#{@blocked?}")
      [x, y] = turn.others
      owner = turn.owner

      # The fault: the OS process stops. The turn stays `running`, owned by the paused node.
      paused_at = SuperPi.Clock.System.monotonic_ms()
      :ok = Support.pause(owner)

      wait_until(
        fn -> Enum.all?([x, y], &(owner.node not in Support.visible_nodes(&1))) end,
        45_000,
        "the other nodes to see the paused owner go"
      )

      new_pid = takeover!(turn, [x, y], owner.node)
      taker = Enum.find([x, y], &(&1.node == node(new_pid)))
      Support.set_gate(taker, true)

      wait_until(
        fn -> match?(%{status: "completed"}, on(taker, :generation_task, [turn.id])) end,
        90_000,
        "the turn to complete on a surviving node"
      )

      paused_ms = SuperPi.Clock.System.monotonic_ms() - paused_at
      assert paused_ms > @lease_ms, "the pause (#{paused_ms} ms) was not longer than the lease"
      assert Support.ledger_count([x, y], turn.key) == 1
      entries_before = on(taker, :history, [turn.id])

      if @blocked? do
        Support.partition(owner, x, unreachable: owner)
        Support.partition(owner, y, unreachable: owner)
      end

      # The node resumes with its old machine, its old lease token, and a model call that its gate
      # still holds.
      :ok = Support.resume(owner)

      wait_until(
        fn -> Node.ping(owner.node) == :pong end,
        30_000,
        "the controller to reach the resumed owner"
      )

      wait_until(
        fn -> not :erpc.call(owner.node, Process, :alive?, [turn.pid], 10_000) end,
        60_000,
        "the stale machine to end"
      )

      if @blocked? do
        assert Map.get(Support.fenced(owner), :heartbeat, 0) >= 1,
               "the stale machine ended, but not by the lease: #{inspect(Support.fenced(owner))}"
      end

      # Its model call returns now. There is no machine left to write or to run the tool.
      Support.set_gate(owner, true)
      Support.heal()
      Support.connect_all(peers)

      SuperPi.Testing.Wait.stays(
        fn -> on(taker, :history, [turn.id]) == entries_before end,
        window: 3_000,
        interval: 200,
        message: "the history to stay as the surviving side left it"
      )

      assert_ran_once!(turn, peers)
      assert on(taker, :generation_task, [turn.id]).attempt == 1
    end
  end
end
