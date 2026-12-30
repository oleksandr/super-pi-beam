defmodule SuperPi.Durable.TaskEngineTest do
  use SuperPi.DataCase, async: false

  # The durable invariants hold when each test ends (`SuperPi.Testing.Invariants`).
  @moduletag :invariants
  use ExUnitProperties

  alias SuperPi.Durable.{Storage, TaskEngine}

  alias SuperPi.Durable.Schemas.Task, as: TaskSchema

  import Ecto.Query

  describe "Property-Based Tests: Fsmx Task State Machine & Recovery (REQ-PBT-03)" do
    property "Fsmx enforces valid transitions and rejects all illegal terminal-to-active transitions" do
      all_statuses = [
        "pending",
        "running",
        "waiting",
        "sleeping",
        "completing",
        "completed",
        "failed",
        "aborted",
        "cancelled",
        "orphaned"
      ]

      check all(
              attempted_transitions <-
                list_of(member_of(all_statuses), min_length: 3, max_length: 12),
              max_runs: 30
            ) do
        conv = Storage.create_conversation!()
        {:ok, initial_task} = TaskEngine.create_task(conv.id, "pi.generation", %{"turn" => 1})

        final_task =
          Enum.reduce(attempted_transitions, initial_task, fn target_status, current_task ->
            was_terminal = TaskSchema.terminal?(current_task)

            case TaskEngine.transition_task(current_task.id, target_status) do
              {:ok, updated} ->
                refute was_terminal,
                       "Terminal state #{current_task.status} must never transition to #{target_status}"

                assert updated.status == target_status
                updated

              {:error, _changeset} ->
                persisted = Repo.get!(TaskSchema, current_task.id)
                assert persisted.status == current_task.status
                current_task
            end
          end)

        assert Repo.get!(TaskSchema, initial_task.id).status == final_task.status
      end
    end

    property "reconcile_on_open! recovers running tasks to pending up to restart_limit and then fails them" do
      check all(
              restart_limit <- integer(1..6),
              crashes <- integer(1..9),
              abandon <- boolean(),
              max_runs: 25
            ) do
        conv = Storage.create_conversation!()

        {:ok, task} =
          TaskEngine.create_task(
            conv.id,
            "pi.tool",
            %{"tool" => "bash"},
            restart_limit: restart_limit,
            abandon_on_restart: abandon
          )

        final_task =
          Enum.reduce_while(1..crashes, task, fn _crash_idx, acc ->
            case acc.status do
              "pending" ->
                {:ok, _running} = TaskEngine.start_task(acc.id)
                [reconciled] = TaskEngine.reconcile_on_open!(conv.id)
                {:cont, reconciled}

              _terminal ->
                {:halt, acc}
            end
          end)

        cond do
          abandon ->
            assert final_task.status == "cancelled"
            assert final_task.attempt == 1

          crashes > restart_limit ->
            assert final_task.status == "failed"
            assert final_task.result["error"] == "restart_limit_exceeded"
            assert final_task.attempt == restart_limit + 1

          true ->
            assert final_task.status == "pending"
            assert final_task.attempt == crashes
        end
      end
    end

    property "parent waiting tasks wake according to all_settled vs fail_fast policies" do
      check all(
              policy <- member_of(["all_settled", "fail_fast"]),
              child_outcomes <-
                list_of(member_of([:complete, :fail]), min_length: 2, max_length: 5),
              max_runs: 25
            ) do
        conv = Storage.create_conversation!()
        {:ok, parent} = TaskEngine.create_task(conv.id, "pi.generation")
        {:ok, parent} = TaskEngine.start_task(parent.id)

        children =
          for {outcome, idx} <- Enum.with_index(child_outcomes, 1) do
            {:ok, child} =
              TaskEngine.create_task(conv.id, "pi.tool", %{"idx" => idx},
                owner_task_id: parent.id
              )

            {:ok, child} = TaskEngine.start_task(child.id)
            {child, outcome}
          end

        child_ids = Enum.map(children, fn {c, _} -> c.id end)
        {:ok, _waiting_parent} = TaskEngine.wait_for_children(parent.id, child_ids, policy)

        Enum.each(children, fn {child, outcome} ->
          case outcome do
            :complete ->
              {:ok, _} = TaskEngine.complete_task(child.id, %{"ok" => true})

            :fail ->
              {:ok, _} = TaskEngine.fail_task(child.id, %{"error" => "boom"})
          end

          current_parent = Repo.get!(TaskSchema, parent.id)

          if policy == "fail_fast" and outcome == :fail do
            assert current_parent.status == "pending"
          end
        end)

        settled_parent = Repo.get!(TaskSchema, parent.id)
        assert settled_parent.status == "pending"
      end
    end

    test "completing task holds result until owned foreground children finish and bottom-up abort drains children first" do
      conv = Storage.create_conversation!()
      {:ok, parent} = TaskEngine.create_task(conv.id, "pi.generation")
      {:ok, parent} = TaskEngine.start_task(parent.id)

      {:ok, child1} = TaskEngine.create_task(conv.id, "pi.tool", %{}, owner_task_id: parent.id)
      {:ok, child1} = TaskEngine.start_task(child1.id)

      # Parent finishes while child1 is still running -> enters "completing"
      {:ok, completing_parent} = TaskEngine.complete_task(parent.id, %{"answer" => "42"})
      assert completing_parent.status == "completing"

      # Once child1 finishes, parent automatically transitions to "completed"
      {:ok, _} = TaskEngine.complete_task(child1.id, %{"output" => "done"})
      assert Repo.get!(TaskSchema, parent.id).status == "completed"

      # Bottom-up subtree abort test
      {:ok, root_task} = TaskEngine.create_task(conv.id, "pi.generation")
      {:ok, root_task} = TaskEngine.start_task(root_task.id)

      {:ok, sub_task} =
        TaskEngine.create_task(conv.id, "pi.tool", %{}, owner_task_id: root_task.id)

      {:ok, _sub_task} = TaskEngine.start_task(sub_task.id)

      aborted_root = TaskEngine.abort_task!(root_task.id)
      assert aborted_root.status == "aborted"
      assert aborted_root.abort_requested == true
      assert Repo.get!(TaskSchema, sub_task.id).status == "aborted"
    end

    test "sleep_until transitions task to sleeping, schedules Oban wake job, and wakes back to pending" do
      conv = Storage.create_conversation!()
      {:ok, task} = TaskEngine.create_task(conv.id, "pi.generation")
      {:ok, task} = TaskEngine.start_task(task.id)

      wake_at = DateTime.add(DateTime.utc_now(), 30, :second)

      {:ok, sleeping} =
        TaskEngine.sleep_until(task.id, wake_at, %{"phase" => "retry_wait", "attempt" => 2})

      assert sleeping.status == "sleeping"
      assert sleeping.phase == "retry_wait"
      assert sleeping.sleep_until == wake_at

      {:ok, woken} = TaskEngine.wake_sleeping_task(task.id)
      assert woken.status == "pending"
      assert woken.sleep_until == nil
    end
  end

  describe "reconcile_on_open! and cluster membership" do
    alias SuperPi.Testing.Membership, as: FakeMembership

    import Ecto.Query

    setup do
      FakeMembership.install!([])
      :ok
    end

    defp running_task_owned_by(owner) do
      conv = Storage.create_conversation!()
      {:ok, task} = TaskEngine.create_task(conv.id, "pi.generation")
      {:ok, _} = TaskEngine.start_task(task.id)
      Repo.update_all(from(t in TaskSchema, where: t.id == ^task.id), set: [owner_node: owner])
      {conv, task}
    end

    test "a running task of another node that is visible is left running" do
      {conv, task} = running_task_owned_by("other@host")
      FakeMembership.set_nodes([:other@host])

      assert TaskEngine.reconcile_on_open!(conv.id) == []
      assert Repo.get!(TaskSchema, task.id).status == "running"
    end

    # A partition hides a live owner, so the other side resets its task at once, before the lease
    # runs out. That is safe since T15: the reset clears the lease token, and the owner is fenced
    # at its next write (see "fencing" in failover_test.exs).
    test "after a simulated partition the owner is not visible and its task is reset" do
      {conv, task} = running_task_owned_by("other@host")
      FakeMembership.set_nodes([:other@host])
      assert TaskEngine.reconcile_on_open!(conv.id) == []

      FakeMembership.set_nodes([])
      assert [reset] = TaskEngine.reconcile_on_open!(conv.id)
      assert reset.id == task.id
      assert reset.status == "pending"
      assert reset.attempt == 1
    end

    # The owner is visible, yet its machine is gone or hung (a stuck BEAM, a lost process). The
    # check is membership only: no lease or heartbeat, so the task stays running for ever.
    test "R23.5: a task of a visible node that made no progress for an hour is taken over" do
      {:ok, _clock} = SuperPi.Testing.Clock.start(utc: DateTime.utc_now())
      {conv, task} = running_task_owned_by("hung@host")
      FakeMembership.set_nodes([:hung@host])

      SuperPi.Testing.Clock.advance(3_600_000)

      reconciled = TaskEngine.reconcile_on_open!(conv.id)

      assert Enum.map(reconciled, & &1.id) == [task.id],
             "R23.5: a running task of a visible but silent owner is never reset " <>
               "(no lease or heartbeat on tasks); reconcile_on_open!/1 reset #{length(reconciled)} " <>
               "task(s), the task is still #{Repo.get!(TaskSchema, task.id).status}"

      assert Repo.get!(TaskSchema, task.id).status == "pending"
    end

    test "a task owned by this node is reset even when it is the only member" do
      {conv, task} = running_task_owned_by(Atom.to_string(node()))
      FakeMembership.set_nodes([node()])

      assert [%{id: id, status: "pending"}] = TaskEngine.reconcile_on_open!(conv.id)
      assert id == task.id
    end
  end

  describe "task leases (R1, R23.5)" do
    alias SuperPi.Testing.Clock
    alias SuperPi.Testing.Membership, as: FakeMembership

    import Ecto.Query

    setup do
      FakeMembership.install!([:peer@host])
      {:ok, _clock} = Clock.start(utc: DateTime.utc_now())
      conv = Storage.create_conversation!()
      {:ok, task} = TaskEngine.create_task(conv.id, "pi.generation")
      %{conv: conv, task: task}
    end

    defp set_owner(task, owner),
      do:
        Repo.update_all(from(t in TaskSchema, where: t.id == ^task.id), set: [owner_node: owner])

    # A process that claims the task and holds the lease, as a machine does. It runs `op` when the
    # test sends `:go`, and reports the result, or `{:exit, reason}` when the process is fenced.
    defp holder(task, op) do
      me = self()

      pid =
        spawn(fn ->
          {:ok, _} = TaskEngine.start_task(task.id, hold: true)
          send(me, {:holding, self()})

          receive do
            :go -> :ok
          end

          result =
            try do
              op.()
            catch
              :exit, reason -> {:exit, reason}
            end

          send(me, {:result, self(), result})
        end)

      assert_receive {:holding, ^pid}, 5_000
      pid
    end

    defp go(pid) do
      send(pid, :go)
      assert_receive {:result, ^pid, result}, 5_000
      result
    end

    test "start_task sets a token and an expiry one lease length ahead on database time", %{
      task: task
    } do
      before_ms = Repo.db_now_ms()
      {:ok, running} = TaskEngine.start_task(task.id)

      assert is_binary(running.lease)
      # SQLite derives the time from `julianday`, a float, so two readings can differ by a
      # millisecond in either direction.
      skew_ms = 5
      assert running.lease_expires_ms >= before_ms + SuperPi.Durable.Lease.ttl_ms() - skew_ms

      assert running.lease_expires_ms <=
               Repo.db_now_ms() + SuperPi.Durable.Lease.ttl_ms() + skew_ms

      {:ok, _} = TaskEngine.transition_task(task.id, "pending")
      {:ok, again} = TaskEngine.start_task(task.id)
      assert again.lease != running.lease
    end

    test "a holder whose task was taken over cannot checkpoint, complete or fail it", %{
      conv: conv,
      task: task
    } do
      ops = [
        fn -> TaskEngine.checkpoint_task(task.id, "p", %{}) end,
        fn -> TaskEngine.complete_task(task.id, %{"x" => 1}) end,
        fn -> TaskEngine.fail_task(task.id, "late") end,
        fn -> TaskEngine.heartbeat(task.id) end
      ]

      for op <- ops do
        if TaskEngine.get_task(task.id).status != "pending",
          do: {:ok, _} = TaskEngine.transition_task(task.id, "pending")

        pid = holder(task, op)
        set_owner(task, "peer@host")
        FakeMembership.set_nodes([])

        assert [%{status: "pending", lease: nil}] = TaskEngine.reconcile_on_open!(conv.id)
        {:ok, taken} = TaskEngine.start_task(task.id)

        assert go(pid) == {:exit, :fenced}

        stored = TaskEngine.get_task(task.id)
        assert stored.status == "running"
        assert stored.lease == taken.lease
        assert stored.phase == taken.phase
      end
    end

    test "a holder that still owns the lease works on the task and then lets it go", %{
      task: task
    } do
      pid =
        holder(task, fn ->
          {:ok, _} = TaskEngine.checkpoint_task(task.id, "p", %{"a" => 1})
          :ok = TaskEngine.heartbeat(task.id)
          {:ok, done} = TaskEngine.complete_task(task.id, %{"ok" => true})
          # The task ended: a further call is the plain invalid-status error, not a fence.
          {done.status, TaskEngine.checkpoint_task(task.id, "p", %{})}
        end)

      assert go(pid) == {"completed", {:error, {:invalid_status, "completed"}}}
    end

    test "a process without a lease is not fenced", %{conv: conv, task: task} do
      {:ok, _} = TaskEngine.start_task(task.id)
      set_owner(task, "peer@host")
      FakeMembership.set_nodes([])
      assert [_] = TaskEngine.reconcile_on_open!(conv.id)
      {:ok, _} = TaskEngine.start_task(task.id)

      assert {:ok, %{phase: "p"}} = TaskEngine.checkpoint_task(task.id, "p", %{})
    end

    test "a holder whose task was taken over appends no entry", %{conv: conv, task: task} do
      pid =
        holder(task, fn ->
          Storage.append_entry!(conv.id, "pi.message", %{"role" => "user", "content" => []})
        end)

      set_owner(task, "peer@host")
      FakeMembership.set_nodes([])
      assert [_] = TaskEngine.reconcile_on_open!(conv.id)
      {:ok, _} = TaskEngine.start_task(task.id)

      assert go(pid) == {:exit, :fenced}

      assert Repo.all(
               from(e in SuperPi.Durable.Schemas.Entry, where: e.conversation_id == ^conv.id)
             ) == []

      # Another process, with no lease, still appends.
      assert %{id: _} =
               Storage.append_entry!(conv.id, "pi.message", %{"role" => "user", "content" => []})
    end

    test "fencing emits telemetry with the task id", %{conv: conv, task: task} do
      handler = "lease-#{System.unique_integer([:positive])}"
      me = self()

      :telemetry.attach(
        handler,
        [:super_pi, :task, :fenced],
        fn _event, measurements, meta, _ -> send(me, {:fenced, measurements, meta}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      pid = holder(task, fn -> TaskEngine.heartbeat(task.id) end)
      set_owner(task, "peer@host")
      FakeMembership.set_nodes([])
      TaskEngine.reconcile_on_open!(conv.id)
      {:ok, _} = TaskEngine.start_task(task.id)
      assert go(pid) == {:exit, :fenced}

      assert_receive {:fenced, %{count: 1},
                      %{task_id: task_id, conversation_id: conv_id, source: :heartbeat}}

      assert {task_id, conv_id} == {task.id, conv.id}
    end

    test "heartbeats keep the lease of a visible owner alive; without them it runs out", %{
      conv: conv,
      task: task
    } do
      lease_ms = SuperPi.Durable.Lease.ttl_ms()
      {:ok, held} = TaskEngine.start_task(task.id, hold: true)
      set_owner(task, "peer@host")

      Clock.advance(lease_ms - 10_000)
      assert TaskEngine.reconcile_on_open!(conv.id) == []
      :ok = TaskEngine.heartbeat(task.id)
      assert TaskEngine.get_task(task.id).lease_expires_ms > held.lease_expires_ms

      # Past the first expiry, inside the extended one.
      Clock.advance(lease_ms - 10_000)
      assert TaskEngine.reconcile_on_open!(conv.id) == []
      assert TaskEngine.get_task(task.id).status == "running"

      # No heartbeat since: the lease ends, the visible owner counts as hung.
      Clock.advance(lease_ms)

      assert [%{status: "pending", lease: nil, lease_expires_ms: nil}] =
               TaskEngine.reconcile_on_open!(conv.id)
    end

    test "a row without a lease expiry (older data) is decided by membership alone", %{
      conv: conv,
      task: task
    } do
      {:ok, _} = TaskEngine.start_task(task.id)

      Repo.update_all(from(t in TaskSchema, where: t.id == ^task.id),
        set: [owner_node: "peer@host", lease: nil, lease_expires_ms: nil]
      )

      Clock.advance(3_600_000)
      assert TaskEngine.reconcile_on_open!(conv.id) == []

      FakeMembership.set_nodes([])
      assert [%{status: "pending"}] = TaskEngine.reconcile_on_open!(conv.id)
    end
  end

  defp running_task(conv, opts \\ []) do
    {:ok, task} = TaskEngine.create_task(conv.id, "pi.generation", %{}, opts)
    {:ok, task} = TaskEngine.start_task(task.id)
    task
  end

  defp running_child(conv, parent) do
    running_task(conv, owner_task_id: parent.id)
  end

  describe "wait_for_children wakeups" do
    test "wait_for_children on children that already completed does not leave the parent waiting" do
      conv = Storage.create_conversation!()
      parent = running_task(conv)
      child = running_child(conv, parent)
      {:ok, _} = TaskEngine.complete_task(child.id, %{})

      {:ok, parent_after} = TaskEngine.wait_for_children(parent.id, [child.id])

      refute parent_after.status == "waiting",
             "parent waits on a child that already settled; nothing will ever wake it"
    end

    test "wait_for_children with an empty child list does not leave the parent waiting" do
      conv = Storage.create_conversation!()
      parent = running_task(conv)

      {:ok, parent_after} = TaskEngine.wait_for_children(parent.id, [])

      refute parent_after.status == "waiting"
    end
  end

  describe "state transition checks" do
    test "start_task on an already running task is rejected" do
      conv = Storage.create_conversation!()
      task = running_task(conv)

      assert {:error, _} = TaskEngine.start_task(task.id),
             "a second worker can claim a task that is already running"
    end

    test "checkpoint_task on a waiting task is rejected" do
      conv = Storage.create_conversation!()
      parent = running_task(conv)

      {:ok, pending_child} =
        TaskEngine.create_task(conv.id, "child", %{}, owner_task_id: parent.id)

      {:ok, waiting} = TaskEngine.wait_for_children(parent.id, [pending_child.id])
      assert waiting.status == "waiting"

      assert {:error, _} = TaskEngine.checkpoint_task(parent.id, "phase2", %{}),
             "checkpoint flipped a waiting task back to running and skipped its wait condition"
    end
  end

  describe "terminal operation idempotence" do
    test "complete_task called twice returns the settled task, not a changeset error" do
      conv = Storage.create_conversation!()
      task = running_task(conv)

      assert {:ok, %TaskSchema{status: "completed"}} =
               TaskEngine.complete_task(task.id, %{"v" => 1})

      assert {:ok, %TaskSchema{status: "completed"}} =
               TaskEngine.complete_task(task.id, %{"v" => 1}),
             "a worker retry cannot tell 'already done' from a real failure"
    end

    test "fail_task aborts live foreground children instead of orphaning them" do
      conv = Storage.create_conversation!()
      parent = running_task(conv)
      child = running_child(conv, parent)

      {:ok, _} = TaskEngine.fail_task(parent.id, %{"error" => "boom"})

      child_after = Repo.get!(TaskSchema, child.id)

      assert child_after.status in ["aborted", "cancelled"],
             "child is still #{child_after.status} under a failed parent"
    end
  end

  # Runs `fun`; returns {:ok, value} or {:raised, exception}.
  defp attempt(fun) do
    {:ok, fun.()}
  rescue
    e -> {:raised, e}
  end

  describe "create_task and wait_for_children input checks" do
    test "create_task for a non-existent conversation returns {:error, _} instead of raising" do
      assert {:ok, {:error, _}} =
               attempt(fn -> TaskEngine.create_task(999_999, "pi.generation") end)
    end

    test "wait_for_children rejects unknown child ids instead of treating them as terminal" do
      conv = Storage.create_conversation!()
      parent = running_task(conv)

      assert {:error, _} = TaskEngine.wait_for_children(parent.id, [999_999])
    end
  end

  describe "reconcile_on_open!" do
    test "recovers a waiting parent whose children are all terminal" do
      conv = Storage.create_conversation!()
      parent = running_task(conv)
      {:ok, child} = TaskEngine.create_task(conv.id, "pi.child", %{}, owner_task_id: parent.id)
      {:ok, _} = TaskEngine.wait_for_children(parent.id, [child.id])

      # Crash window: the child settled but the parent was never woken.
      Repo.update!(Ecto.Changeset.change(child, status: "completed"))

      TaskEngine.reconcile_on_open!(conv.id)

      assert Repo.get!(TaskSchema, parent.id).status != "waiting",
             "parent stays waiting forever on already-settled children"
    end

    test "recovers a completing task whose children have settled" do
      conv = Storage.create_conversation!()
      parent = running_task(conv)
      {:ok, child} = TaskEngine.create_task(conv.id, "pi.child", %{}, owner_task_id: parent.id)
      {:ok, completing} = TaskEngine.complete_task(parent.id, %{"ok" => true})
      assert completing.status == "completing"

      Repo.update!(Ecto.Changeset.change(child, status: "completed"))

      TaskEngine.reconcile_on_open!(conv.id)

      assert Repo.get!(TaskSchema, parent.id).status == "completed",
             "completing task is never completed after its children settled"
    end

    test "calling reconcile_on_open! twice is idempotent and preserves durable task invariants" do
      conv = Storage.create_conversation!()

      resumable = running_task(conv, restart_limit: 3)
      abandoned = running_task(conv, abandon_on_restart: true)

      exhausted = running_task(conv, restart_limit: 1)
      Repo.update!(Ecto.Changeset.change(exhausted, attempt: 1))

      waiting_parent = running_task(conv)

      {:ok, waiting_child} =
        TaskEngine.create_task(conv.id, "pi.child", %{}, owner_task_id: waiting_parent.id)

      {:ok, _} = TaskEngine.wait_for_children(waiting_parent.id, [waiting_child.id])
      Repo.update!(Ecto.Changeset.change(waiting_child, status: "completed"))

      completing_parent = running_task(conv)

      {:ok, completing_child} =
        TaskEngine.create_task(conv.id, "pi.child", %{}, owner_task_id: completing_parent.id)

      {:ok, _} = TaskEngine.complete_task(completing_parent.id, %{"ok" => true})
      Repo.update!(Ecto.Changeset.change(completing_child, status: "completed"))

      aborted_completing_parent = running_task(conv)

      {:ok, aborted_completing_child} =
        TaskEngine.create_task(conv.id, "pi.child", %{},
          owner_task_id: aborted_completing_parent.id
        )

      {:ok, _} = TaskEngine.complete_task(aborted_completing_parent.id, %{"ok" => true})

      Repo.update!(Ecto.Changeset.change(aborted_completing_parent, abort_requested: true))
      Repo.update!(Ecto.Changeset.change(aborted_completing_child, status: "aborted"))

      first_reconciled = TaskEngine.reconcile_on_open!(conv.id)
      assert Enum.map(first_reconciled, & &1.id) == [resumable.id, abandoned.id, exhausted.id]

      assert Repo.get!(TaskSchema, resumable.id).status == "pending"
      assert Repo.get!(TaskSchema, resumable.id).attempt == 1
      assert Repo.get!(TaskSchema, abandoned.id).status == "cancelled"
      assert Repo.get!(TaskSchema, exhausted.id).status == "failed"
      assert Repo.get!(TaskSchema, waiting_parent.id).status == "pending"
      assert Repo.get!(TaskSchema, completing_parent.id).status == "completed"
      assert Repo.get!(TaskSchema, aborted_completing_parent.id).status == "aborted"

      snapshot = fn ->
        Repo.all(
          from(t in TaskSchema,
            where: t.conversation_id == ^conv.id,
            order_by: [asc: t.id]
          )
        )
        |> Enum.map(fn t ->
          {t.id, t.status, t.attempt, t.lease, t.lease_expires_ms, t.result, t.updated_seq}
        end)
      end

      after_first = snapshot.()

      Enum.each(after_first, fn {_id, _status, _attempt, lease, lease_expires_ms, _result, _seq} ->
        assert is_nil(lease)
        assert is_nil(lease_expires_ms)
      end)

      assert TaskEngine.reconcile_on_open!(conv.id) == []
      assert snapshot.() == after_first
    end

    test "wakes a fail_fast waiting parent when a child failed before crash and is idempotent" do
      conv = Storage.create_conversation!()
      parent = running_task(conv)

      {:ok, failed_child} =
        TaskEngine.create_task(conv.id, "pi.child", %{}, owner_task_id: parent.id)

      {:ok, pending_child} =
        TaskEngine.create_task(conv.id, "pi.child", %{}, owner_task_id: parent.id)

      {:ok, _} =
        TaskEngine.wait_for_children(parent.id, [failed_child.id, pending_child.id], "fail_fast")

      Repo.update!(Ecto.Changeset.change(failed_child, status: "failed"))

      assert TaskEngine.reconcile_on_open!(conv.id) == []
      after_first = Repo.get!(TaskSchema, parent.id)
      assert after_first.status == "pending"
      assert is_nil(after_first.lease)

      assert TaskEngine.reconcile_on_open!(conv.id) == []
      after_second = Repo.get!(TaskSchema, parent.id)
      assert after_second.status == "pending"
      assert after_second.updated_seq == after_first.updated_seq
    end
  end

  describe "create_task invariant checks" do
    test "rejects negative restart_limit with an invariant violation" do
      conv = Storage.create_conversation!()

      assert_raise RuntimeError, ~r/invariant violation: restart_limit/, fn ->
        TaskEngine.create_task(conv.id, "pi.generation", %{}, restart_limit: -1)
      end
    end
  end

  describe "abort_task!" do
    test "a missing task id returns {:error, :not_found} instead of raising" do
      assert {:ok, {:error, :not_found}} = attempt(fn -> TaskEngine.abort_task!(999_999) end)
    end

    test "aborting a completing target sets abort_requested on it" do
      conv = Storage.create_conversation!()
      parent = running_task(conv)
      {:ok, _child} = TaskEngine.create_task(conv.id, "pi.child", %{}, owner_task_id: parent.id)
      {:ok, %{status: "completing"}} = TaskEngine.complete_task(parent.id, %{"ok" => true})

      TaskEngine.abort_task!(parent.id)

      assert Repo.get!(TaskSchema, parent.id).abort_requested == true,
             "child settling completes the target first; abort_requested is never recorded"
    end
  end

  describe "create_task owner state" do
    test "a completed owner does not accept a child" do
      conv = Storage.create_conversation!()
      {:ok, owner} = TaskEngine.create_task(conv.id, "o")
      {:ok, _} = TaskEngine.start_task(owner.id)
      {:ok, _} = TaskEngine.complete_task(owner.id, %{})

      assert {:error, :invalid_owner_state} =
               TaskEngine.create_task(conv.id, "c", %{}, owner_task_id: owner.id)
    end
  end
end
