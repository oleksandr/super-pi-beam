defmodule SuperPi.Cluster.HungWriterTest do
  @moduledoc """
  A node that freezes in the middle of a write (R2, R23.5). Every write takes the row
  `record_ids('global_seq')` first (`Storage.next_seq!/0`) and holds it until the commit. A frozen
  node keeps its transaction open: PostgreSQL still sees a live connection, so the lock is never
  released, and every other node queues behind it.

  The test holds the row on one node, freezes the node (`SIGSTOP`), and writes from another node.
  A writer must not wait for ever on a node that is gone. A fix can bound the wait (a
  `lock_timeout`) or end the stale session (`idle_in_transaction_session_timeout`).

  The test is tagged `:known_bug` and fails today: the session of the frozen node stays `idle in
  transaction` for ever, and each write on another node waits 15 s for the row, then fails. The
  module has no `:cluster` tag (`--only cluster` would run it, see `ClusterFaultCase`). Run it with

      make test-cluster-faults CLUSTER_FAULT_ARGS="--only known_bug" \\
        CLUSTER_FAULT_FILES=test/super_pi/cluster/hung_writer_test.exs

  The task that fixes the defect removes the tag and adds `@moduletag :cluster`.
  """
  use SuperPi.ClusterFaultCase, known_bug: true

  # The write of a healthy cluster takes milliseconds. A fix that ends the stale session by a
  # timeout needs the length of that timeout.
  @write_deadline_ms 60_000

  @tag :known_bug
  test "a node frozen inside a transaction does not block the writes of the other nodes", ctx do
    peers = start_cluster!(ctx, 3)
    [frozen, writer | _] = peers

    holder = on(frozen, :hold_global_seq, [self()])
    assert_receive :seq_held, 10_000

    # The cleanup runs before the case teardown: the frozen node continues and lets go of the row.
    on_exit(fn ->
      Support.resume_quietly(frozen)
      send(holder, :release)
    end)

    # The fault: the OS process stops with its transaction open.
    :ok = Support.pause(frozen)

    result =
      try do
        wait_until(
          fn ->
            try do
              :erpc.call(writer.node, Support, :create_conversation, [], 30_000)
            rescue
              _ -> false
            end
          end,
          @write_deadline_ms,
          "a write on another node to succeed"
        )
      rescue
        error in ExUnit.AssertionError ->
          activity = :erpc.call(writer.node, Support, :pg_activity, [], 30_000)

          reraise %{error | message: error.message <> "\nactive sessions: #{inspect(activity)}"},
                  __STACKTRACE__
      end

    ctx |> conversation_registered(result)
  end

  defp conversation_registered(%{state: state}, id), do: :ets.insert(state, {:conv, id})
end
