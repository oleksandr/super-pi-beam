defmodule SuperPi.Cluster.KillTest do
  @moduledoc """
  `SIGKILL` of the node that owns a turn (R6, T17, T30). The node ends without a shutdown, so
  its machine, its timers and its ledger are gone.

  The backoff scenario: the first model call of the turn fails with a provider backoff of 10 s
  (`SuperPi.ClusterSupport.Script`). The machine parks the task as `sleeping` and arms a wake
  timer. Oban runs in manual mode on the peers, so the wake job never runs: only a machine that
  re-arms the timer after a restart (`Machine.resume_or_idle/1`) can finish the turn.
  """
  use SuperPi.ClusterFaultCase

  @script %{backoff_ms: 10_000}

  test "baseline: with no fault a turn that sleeps in a backoff wakes up and completes once",
       ctx do
    peers = start_cluster!(ctx, 3, script: @script)
    turn = begin_turn!(ctx, peers, "baseline-backoff", status: "sleeping", gate: :open)

    wait_until(
      fn -> match?(%{status: "completed"}, on(turn.owner, :generation_task, [turn.id])) end,
      90_000,
      "the turn to wake up and complete"
    )

    assert_receive {:turn, "baseline-backoff", {:ok, _}}, 5_000
    assert_ran_once!(turn, peers)
    assert Support.fenced(turn.owner) == %{}
  end

  test "the owner is killed during a backoff: a survivor resumes the turn once", ctx do
    peers = start_cluster!(ctx, 3, script: @script)
    turn = begin_turn!(ctx, peers, "kill-backoff", status: "sleeping", gate: :open)

    # The fault: the OS process ends. Its sockets close, so the others see the node go at once.
    :ok = Support.kill(turn.owner)
    wait_until(fn -> not Support.os_alive?(turn.owner) end, 10_000, "the owner process to end")

    wait_until(
      fn -> Enum.all?(turn.others, &(turn.owner.node not in Support.visible_nodes(&1))) end,
      45_000,
      "the survivors to see the owner go"
    )

    # The task was `sleeping` and must stay so until a machine resumes it: no survivor ran it.
    assert %{status: "sleeping"} = on(hd(turn.others), :generation_task, [turn.id])

    takeover!(turn, turn.others, turn.owner.node, resumed: false)

    wait_until(
      fn -> match?(%{status: "completed"}, on(hd(turn.others), :generation_task, [turn.id])) end,
      90_000,
      "the survivor to resume the sleeping turn and complete it"
    )

    assert_ran_once!(turn, turn.others)
  end

  test "the owner is killed during a model call: a survivor resumes the turn once", ctx do
    peers = start_cluster!(ctx, 3)
    turn = begin_turn!(ctx, peers, "kill-in-flight")

    :ok = Support.kill(turn.owner)
    wait_until(fn -> not Support.os_alive?(turn.owner) end, 10_000, "the owner process to end")

    wait_until(
      fn -> Enum.all?(turn.others, &(turn.owner.node not in Support.visible_nodes(&1))) end,
      45_000,
      "the survivors to see the owner go"
    )

    new_pid = takeover!(turn, turn.others, turn.owner.node)
    taker = Enum.find(turn.others, &(&1.node == node(new_pid)))
    Support.set_gate(taker, true)

    wait_until(
      fn -> match?(%{status: "completed"}, on(taker, :generation_task, [turn.id])) end,
      90_000,
      "the resumed turn to complete"
    )

    assert on(taker, :generation_task, [turn.id]).attempt == 1
    assert_ran_once!(turn, turn.others)
  end
end
