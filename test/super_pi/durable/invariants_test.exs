defmodule SuperPi.Durable.InvariantsTest do
  @moduledoc """
  Planted violations of every invariant are found. A sound state has none. The tests insert
  broken rows through `Repo`, behind the engine, because the engine never writes them.
  """
  use SuperPi.DataCase, async: false

  # These tests plant violations on purpose, so the check at the end of a test would fail them.
  @moduletag invariants: false

  alias SuperPi.Durable.{Invariants, Storage, Submissions, TaskEngine}
  alias SuperPi.Durable.Schemas.{Conversation, Document, DocumentRevision, Entry, Submission}
  alias SuperPi.Durable.Schemas.Task, as: TaskSchema
  alias SuperPi.Testing.Invariants, as: TestInvariants
  alias SuperPi.Workers.InvariantWorker

  defp conversation, do: Storage.create_conversation!()

  defp append(conv, data), do: Storage.append_entry!(conv.id, "pi.message", data)

  defp user(conv, text),
    do: append(conv, %{"role" => "user", "content" => [%{"type" => "text", "text" => text}]})

  defp assistant_calls(conv, ids) do
    content = for id <- ids, do: %{"type" => "tool_call", "id" => id, "name" => "read"}
    append(conv, %{"role" => "assistant", "content" => content})
  end

  defp result(conv, id),
    do:
      append(conv, %{"role" => "tool", "tool_call_id" => id, "name" => "read", "content" => "ok"})

  defp task(conv, status) do
    {:ok, created} = TaskEngine.create_task(conv.id, "pi.generation", %{})
    set_task(created.id, status: status)
    Repo.get!(TaskSchema, created.id)
  end

  defp set_task(id, fields),
    do: Repo.update_all(from(t in TaskSchema, where: t.id == ^id), set: fields)

  defp kinds(violations), do: violations |> Enum.map(& &1.kind) |> Enum.sort()

  # Planting an orphan needs the foreign keys off. The sandbox transaction is rolled back, so
  # neither setting outlives the test.
  defp without_foreign_keys do
    if Repo.active_repo() == SuperPi.Repo.Postgres,
      do: Repo.query!("SET LOCAL session_replication_role = replica"),
      else: Repo.query!("PRAGMA defer_foreign_keys = ON")
  end

  describe "a sound state" do
    test "an empty database has no violation" do
      assert Invariants.check() == []
      assert TestInvariants.assert_invariants!() == :ok
    end

    test "a conversation with calls, results, tasks, a fork and a submission has none" do
      conv = conversation()
      user(conv, "hi")
      assistant_calls(conv, ["a", "b"])
      result(conv, "a")
      result(conv, "b")

      entry =
        append(conv, %{"role" => "assistant", "content" => [%{"type" => "text", "text" => "x"}]})

      fork = Storage.fork_conversation!(conv.id, entry.id)
      assert is_struct(fork, Conversation)

      {:ok, parent} = TaskEngine.create_task(conv.id, "pi.generation", %{})
      {:ok, parent} = TaskEngine.start_task(parent.id)
      {:ok, child} = TaskEngine.create_task(conv.id, "pi.tool", %{}, owner_task_id: parent.id)
      {:ok, _} = TaskEngine.start_task(child.id)
      {:ok, _} = TaskEngine.complete_task(child.id, %{})
      {:ok, _} = TaskEngine.complete_task(parent.id, %{})

      assert {:ok, _placed} = Submissions.place_turn(fork.id, "req-1", [], "p")

      assert Invariants.check() == []
    end

    test "format/1 lists each violation on its own line" do
      conv = conversation()
      assistant_calls(conv, ["a"])
      user(conv, "next")
      text = Invariants.format(Invariants.check())
      assert text =~ "tool_call_without_result"
      assert text =~ "conversation #{conv.id}"
    end
  end

  describe "tool calls" do
    test "a call without a result is found when the history moved on" do
      conv = conversation()
      entry = assistant_calls(conv, ["a"])
      user(conv, "next")

      assert [%{kind: :tool_call_without_result, conversation_id: id, message: message}] =
               Invariants.check()

      assert id == conv.id
      assert message =~ "entry #{entry.id}"
      assert message =~ "\"a\""
    end

    test "a call with two results is found" do
      conv = conversation()
      assistant_calls(conv, ["a"])
      result(conv, "a")
      result(conv, "a")

      assert kinds(Invariants.check()) == [:tool_call_multiple_results]
    end

    test "only the call without a result is found among several" do
      conv = conversation()
      assistant_calls(conv, ["a", "b", "c"])
      result(conv, "a")
      result(conv, "c")
      user(conv, "next")

      assert [%{kind: :tool_call_without_result, message: message}] = Invariants.check()
      assert message =~ "\"b\""
    end

    test "a repeated call id is paired by position" do
      conv = conversation()
      assistant_calls(conv, ["call_1"])
      result(conv, "call_1")
      assistant_calls(conv, ["call_1"])
      user(conv, "next")

      assert [%{kind: :tool_call_without_result}] = Invariants.check()

      result(conv, "call_1")
      assert [] = Invariants.check(only: [:tool_calls])
    end

    test "the open calls of a running turn are not a violation" do
      conv = conversation()
      _running = task(conv, "running")
      assistant_calls(conv, ["a", "b"])
      result(conv, "a")

      assert Invariants.check() == []
    end

    test "a live task excuses only the newest assistant entry with calls" do
      conv = conversation()
      _running = task(conv, "running")
      assistant_calls(conv, ["old"])
      assistant_calls(conv, ["new"])

      assert [%{kind: :tool_call_without_result, message: message}] = Invariants.check()
      assert message =~ "\"old\""
    end

    test "a call that a restart left without a result is repaired by the context, not a violation" do
      conv = conversation()
      resumed = task(conv, "completed")
      set_task(resumed.id, attempt: 1)
      assistant_calls(conv, ["a"])
      user(conv, "next")

      assert Invariants.check() == []

      # The history that the provider sees has the synthetic result.
      messages = SuperPi.Durable.Context.derive(conv.id).messages
      assert Enum.any?(messages, &(&1["details"] == %{"repaired" => true}))
    end

    test "a finished turn with no restart and an open call is a violation" do
      conv = conversation()
      task(conv, "completed")
      assistant_calls(conv, ["a"])

      assert kinds(Invariants.check()) == [:tool_call_without_result]
    end
  end

  describe "leases" do
    test "a terminal task with a live lease is found" do
      conv = conversation()
      {:ok, created} = TaskEngine.create_task(conv.id, "pi.generation", %{})
      {:ok, running} = TaskEngine.start_task(created.id)
      assert running.lease
      set_task(running.id, status: "completed")

      assert [%{kind: :terminal_task_leased, task_id: id, conversation_id: cid}] =
               Invariants.check()

      assert {id, cid} == {running.id, conv.id}
    end

    test "an expired lease on a terminal task is not a violation" do
      conv = conversation()
      {:ok, created} = TaskEngine.create_task(conv.id, "pi.generation", %{})
      {:ok, running} = TaskEngine.start_task(created.id)
      set_task(running.id, status: "failed", lease_expires_ms: 1)

      assert Invariants.check() == []
    end

    test "every terminal transition of the engine clears the lease" do
      conv = conversation()

      for finish <- [
            &TaskEngine.complete_task(&1, %{}),
            &TaskEngine.fail_task(&1, "boom"),
            &TaskEngine.cancel_task(&1, %{}),
            &TaskEngine.abort_task!/1
          ] do
        {:ok, created} = TaskEngine.create_task(conv.id, "pi.generation", %{})
        {:ok, running} = TaskEngine.start_task(created.id)
        assert running.lease
        finish.(running.id)

        settled = Repo.get!(TaskSchema, running.id)
        assert TaskSchema.terminal?(settled)
        assert {settled.lease, settled.lease_expires_ms} == {nil, nil}
      end

      assert Invariants.check() == []
    end
  end

  describe "seqs" do
    test "a repeated entry seq is found when the unique index is missing" do
      conv = conversation()
      first = user(conv, "a")
      second = user(conv, "b")
      Repo.query!("DROP INDEX entries_conversation_id_seq_index")
      Repo.update_all(from(e in Entry, where: e.id == ^second.id), set: [seq: first.seq])

      assert kinds(Invariants.check()) == [:duplicate_seq]
    end

    test "a repeated revision seq of one document is found when the unique index is missing" do
      conv = conversation()
      doc = Repo.one!(from(d in Document, where: d.scope_id == ^conv.id, limit: 1))
      rev = Repo.one!(from(r in DocumentRevision, where: r.document_id == ^doc.id, limit: 1))
      Repo.query!("DROP INDEX document_revisions_document_id_seq_index")

      Repo.insert!(%DocumentRevision{
        document_id: doc.id,
        seq: rev.seq,
        version: 1,
        is_checkpoint_base: true,
        value: %{}
      })

      assert [%{kind: :duplicate_seq, conversation_id: id, message: message}] =
               Invariants.check()

      assert id == conv.id
      assert message =~ "document #{doc.id}"
    end

    test "an entry whose seq is below the entry before it is found" do
      conv = conversation()
      user(conv, "a")
      second = user(conv, "b")
      Repo.update_all(from(e in Entry, where: e.id == ^second.id), set: [seq: 0])

      assert [%{kind: :seq_out_of_order, conversation_id: id}] = Invariants.check()
      assert id == conv.id
    end

    test "a seq above the global counter is found, because the next one would repeat it" do
      conv = conversation()
      entry = user(conv, "a")
      counter = Storage.current_seq()
      Repo.update_all(from(e in Entry, where: e.id == ^entry.id), set: [seq: counter + 1_000])

      assert [%{kind: :seq_beyond_counter, conversation_id: id, message: message}] =
               Invariants.check()

      assert id == conv.id
      assert message =~ "entries #{entry.id}"
    end

    # A writer that commits while the check runs gets a seq above the counter that the check read
    # first (R27). The sweep hit this when a restarted machine recovered during the check. The
    # check reads the counter again after the rows, and the counter only grows.
    test "a commit that lands during the check is not a seq above the counter" do
      conv = conversation()
      user(conv, "a")

      once = :atomics.new(1, [])
      checker = self()
      id = {:counter_read_hook, make_ref()}
      event = Repo.active_repo().config()[:telemetry_prefix] ++ [:query]

      :telemetry.attach(
        id,
        event,
        fn _event, _measurements, metadata, _config ->
          if self() == checker and metadata.query =~ "FROM record_ids" and
               :atomics.compare_exchange(once, 1, 0, 1) == :ok do
            user(conv, "written between the counter read and the row reads")
          end
        end,
        nil
      )

      violations =
        try do
          Invariants.check(only: [:seqs])
        after
          :telemetry.detach(id)
        end

      assert :atomics.get(once, 1) == 1, "the commit did not happen during the check"
      assert violations == []
      assert Invariants.check() == []
    end

    test "a revision older than its document, and a document retired before its creation" do
      conv = conversation()
      doc = Repo.one!(from(d in Document, where: d.scope_id == ^conv.id, limit: 1))

      Repo.update_all(from(r in DocumentRevision, where: r.document_id == ^doc.id),
        set: [seq: 0]
      )

      Repo.update_all(from(d in Document, where: d.id == ^doc.id), set: [retired_seq: 0])

      violations = Invariants.check()
      assert Enum.uniq(kinds(violations)) == [:document_seq_order]
      assert length(violations) == 2
    end
  end

  describe "conversations" do
    test "entries, tasks and submissions without a conversation are found" do
      conv = conversation()
      seq = Storage.next_seq!()

      without_foreign_keys()

      Repo.insert!(%Entry{conversation_id: 9_999, seq: seq, kind: "pi.message", data: %{}})
      {:ok, created} = TaskEngine.create_task(conv.id, "pi.generation", %{})
      set_task(created.id, conversation_id: 9_998)

      Repo.insert!(%Submission{
        conversation_id: 9_997,
        status: "queued",
        created_seq: seq,
        updated_seq: seq
      })

      violations = Invariants.check()

      assert kinds(violations) == [
               :missing_conversation,
               :missing_conversation,
               :missing_conversation
             ]

      assert violations |> Enum.map(& &1.conversation_id) |> Enum.sort() == [9_997, 9_998, 9_999]
      assert Enum.any?(violations, &(&1.task_id == created.id))
    end
  end

  describe "task tree and fork links" do
    test "a task owned by a missing task is found" do
      conv = conversation()
      child = task(conv, "pending")
      set_task(child.id, owner_task_id: 9_999)

      assert [%{kind: :broken_task_link, task_id: id}] = Invariants.check()
      assert id == child.id
    end

    test "a live foreground child of a settled owner is found, a background one is not" do
      conv = conversation()
      owner = task(conv, "running")
      {:ok, child} = TaskEngine.create_task(conv.id, "pi.tool", %{}, owner_task_id: owner.id)

      {:ok, background} =
        TaskEngine.create_task(conv.id, "pi.tool", %{}, owner_task_id: owner.id, background: true)

      set_task(owner.id, status: "completed")
      assert background.id

      assert [%{kind: :broken_task_link, task_id: id}] = Invariants.check()
      assert id == child.id
    end

    test "a waiting task that waits on a missing task is found" do
      conv = conversation()
      waiting = task(conv, "waiting")
      other = task(conv, "pending")
      set_task(waiting.id, waiting_on_task_ids: %{"ids" => [other.id, 9_999]})

      assert [%{kind: :broken_task_link, task_id: id, message: message}] = Invariants.check()
      assert id == waiting.id
      assert message =~ "9999"
    end

    test "a loop in the task tree is found" do
      conv = conversation()
      a = task(conv, "pending")
      b = task(conv, "pending")
      set_task(a.id, owner_task_id: b.id)
      set_task(b.id, owner_task_id: a.id)

      violations = Invariants.check()
      assert kinds(violations) == [:broken_task_link, :broken_task_link]
      assert violations |> Enum.map(& &1.task_id) |> Enum.sort() == [a.id, b.id]
    end

    test "a conversation owned by a missing task, and an owner kind that disagrees" do
      owned = conversation()
      ownerless = conversation()
      without_foreign_keys()

      Repo.update_all(from(c in Conversation, where: c.id == ^owned.id),
        set: [owner_kind: "task", owner_task_id: 9_999]
      )

      Repo.update_all(from(c in Conversation, where: c.id == ^ownerless.id),
        set: [owner_kind: "task"]
      )

      violations = Invariants.check()
      assert kinds(violations) == [:broken_conversation_link, :broken_conversation_link]

      assert violations |> Enum.map(& &1.conversation_id) |> Enum.sort() == [
               owned.id,
               ownerless.id
             ]
    end

    test "a fork of a missing conversation, and a fork entry of another conversation" do
      a = conversation()
      b = conversation()
      entry = user(a, "x")
      forked_wrong = conversation()
      forked_missing = conversation()
      without_foreign_keys()

      Repo.update_all(from(c in Conversation, where: c.id == ^forked_wrong.id),
        set: [parent_conversation_id: b.id, parent_entry_id: entry.id]
      )

      Repo.update_all(from(c in Conversation, where: c.id == ^forked_missing.id),
        set: [parent_conversation_id: 9_999]
      )

      violations = Invariants.check()
      assert kinds(violations) == [:broken_conversation_link, :broken_conversation_link]

      assert violations |> Enum.map(& &1.conversation_id) |> Enum.sort() ==
               Enum.sort([forked_wrong.id, forked_missing.id])
    end

    test "a loop in the fork tree is found" do
      a = conversation()
      b = conversation()

      Repo.update_all(from(c in Conversation, where: c.id == ^a.id),
        set: [parent_conversation_id: b.id]
      )

      Repo.update_all(from(c in Conversation, where: c.id == ^b.id),
        set: [parent_conversation_id: a.id]
      )

      violations = Invariants.check()
      assert kinds(violations) == [:broken_conversation_link, :broken_conversation_link]
    end
  end

  describe "submissions" do
    test "an accepted submission whose task is gone is found" do
      conv = conversation()
      assert {:ok, %{task: task}} = Submissions.place_turn(conv.id, "req-1", [], "p")
      assert Invariants.check() == []

      Repo.delete_all(from(t in TaskSchema, where: t.id == ^task.id))

      assert [%{kind: :submission_without_task, conversation_id: id, message: message}] =
               Invariants.check()

      assert id == conv.id
      assert message =~ "#{task.id}"
    end

    test "a submission without a task id in its payload is found, a queued one is not" do
      conv = conversation()
      seq = Storage.next_seq!()

      for {request_id, status} <- [{"q", "queued"}, {"p", "placed"}] do
        Repo.insert!(%Submission{
          conversation_id: conv.id,
          request_id: request_id,
          status: status,
          created_seq: seq,
          updated_seq: seq
        })
      end

      assert [%{kind: :submission_without_task}] = Invariants.check()
    end

    test "a submission whose task is in another conversation is found" do
      conv = conversation()
      other = conversation()
      assert {:ok, %{task: task}} = Submissions.place_turn(conv.id, "req-1", [], "p")
      set_task(task.id, conversation_id: other.id)

      assert [%{kind: :submission_without_task, conversation_id: id}] = Invariants.check()
      assert id == conv.id
    end
  end

  describe "options and the test helper" do
    test ":only and :except pick check groups" do
      conv = conversation()
      assistant_calls(conv, ["a"])
      user(conv, "next")

      assert kinds(Invariants.check(only: [:tool_calls])) == [:tool_call_without_result]
      assert Invariants.check(only: [:leases, :seqs]) == []
      assert Invariants.check(except: [:tool_calls]) == []

      assert Invariants.groups() == [
               :tool_calls,
               :leases,
               :seqs,
               :conversations,
               :links,
               :submissions
             ]
    end

    test "assert_invariants!/0 raises with every violation" do
      conv = conversation()
      assistant_calls(conv, ["a"])
      assistant_calls(conv, ["b"])
      user(conv, "next")

      error = assert_raise ExUnit.AssertionError, fn -> TestInvariants.assert_invariants!() end
      assert error.message =~ "2 durable invariant violations"
      assert error.message =~ "\"a\""
      assert error.message =~ "\"b\""
      assert TestInvariants.assert_invariants!(except: [:tool_calls]) == :ok
    end

    test "enabled?/1 follows the :invariants tag" do
      assert TestInvariants.enabled?(%{invariants: true})
      refute TestInvariants.enabled?(%{invariants: false})
    end
  end

  describe "the scheduled job" do
    setup do
      ref = make_ref()
      test = self()

      :telemetry.attach(
        {__MODULE__, ref},
        [:super_pi, :invariants, :violation],
        fn _event, measurements, metadata, _config ->
          send(test, {:violation, measurements, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach({__MODULE__, ref}) end)
    end

    test "a clean state emits nothing" do
      assert :ok = InvariantWorker.perform(%Oban.Job{})
      refute_received {:violation, _, _}
    end

    test "each violation emits one event with its kind and ids" do
      conv = conversation()
      assistant_calls(conv, ["a"])
      assistant_calls(conv, ["b"])
      user(conv, "next")
      leased = task(conv, "running")

      set_task(leased.id,
        status: "completed",
        lease: "token",
        lease_expires_ms: 9_999_999_999_999
      )

      assert :ok = InvariantWorker.perform(%Oban.Job{})

      assert_received {:violation, %{count: 1}, %{kind: :terminal_task_leased, task_id: task_id}}
      assert task_id == leased.id

      for _ <- 1..2 do
        assert_received {:violation, %{count: 1},
                         %{kind: :tool_call_without_result, conversation_id: conversation_id}}

        assert conversation_id == conv.id
      end

      refute_received {:violation, _, _}
    end

    test "the cron entry exists only when the check is on" do
      previous = Application.get_env(:super_pi, :invariant_check)

      on_exit(fn ->
        if previous == nil,
          do: Application.delete_env(:super_pi, :invariant_check),
          else: Application.put_env(:super_pi, :invariant_check, previous)
      end)

      entry = {"*/10 * * * *", InvariantWorker}
      crontab = fn -> SuperPi.Application.oban_config() |> cron_entries() end

      Application.put_env(:super_pi, :invariant_check, false)
      refute entry in crontab.()
      assert {"* * * * *", SuperPi.Workers.ScheduleTickWorker} in crontab.()

      Application.put_env(:super_pi, :invariant_check, true)
      assert entry in crontab.()
      assert {"* * * * *", SuperPi.Workers.ScheduleTickWorker} in crontab.()
    end

    test "the check is off in the default config" do
      assert Application.get_env(:super_pi, :invariant_check, false) == false
    end

    defp cron_entries(config) do
      config
      |> Keyword.fetch!(:plugins)
      |> Enum.flat_map(fn
        {Oban.Plugins.Cron, opts} -> Keyword.fetch!(opts, :crontab)
        _other -> []
      end)
    end
  end
end
