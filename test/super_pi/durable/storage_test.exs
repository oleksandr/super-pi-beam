defmodule SuperPi.Durable.StorageTest do
  use SuperPi.DataCase, async: false
  use ExUnitProperties

  alias SuperPi.Durable.{DeferredFlusher, Doc, Storage}
  alias SuperPi.Durable.TaskEngine
  alias SuperPi.Durable.Schemas.Conversation
  alias SuperPi.Durable.Schemas.Document
  alias SuperPi.Durable.Schemas.DocumentRevision
  alias SuperPi.Durable.Schemas.Entry

  describe "root conversation and 5 built-in documents" do
    test "lazily creates root conversation (id=1) with built-in documents" do
      root =
        Storage.ensure_root_conversation!(%{
          "model" => "claude-sonnet-4",
          "thinkingLevel" => "medium"
        })

      assert root.id == 1
      assert root.owner_kind == "ownerless"

      agent_doc = Doc.snapshot("conversation", root.id, "pi.agent")
      assert agent_doc == %{"model" => "claude-sonnet-4", "thinkingLevel" => "medium"}

      provider_doc = Doc.snapshot("conversation", root.id, "pi.provider")
      assert is_binary(provider_doc["sessionId"])
      assert String.length(provider_doc["sessionId"]) == 36

      assert Doc.snapshot("conversation", root.id, "pi.live") == %{"status" => "idle"}
      assert Doc.snapshot("conversation", root.id, "pi.inbox") == %{"queued" => []}

      assert Doc.snapshot("conversation", root.id, "pi.usage") == %{
               "inputTokens" => 0,
               "outputTokens" => 0,
               "costUsd" => 0.0
             }

      root2 = Storage.ensure_root_conversation!(%{"model" => "ignored"})
      assert root2.id == 1
      assert Doc.snapshot("conversation", root2.id, "pi.agent") == agent_doc
      assert Doc.snapshot("conversation", root2.id, "pi.provider") == provider_doc
    end
  end

  describe "seeded ids" do
    test "a conversation transcript is repeatable for a fixed seed" do
      SuperPi.Testing.Id.install(11)
      first = Storage.create_conversation!()
      first_session = Doc.snapshot("conversation", first.id, "pi.provider")["sessionId"]

      SuperPi.Testing.Id.install(11)
      second = Storage.create_conversation!()
      second_session = Doc.snapshot("conversation", second.id, "pi.provider")["sessionId"]

      assert first.id != second.id
      assert first_session == second_session
      assert first_session == "00000000-0001-" <> binary_part(first_session, 14, 22)
    end
  end

  describe "a rolled-back commit (R27)" do
    # A rollback must leave no trace of the commit: no seq above the counter, no cached document
    # value from it, and the staged documents it drained are still staged, readable, and written
    # by the next commit.
    test "leaves no cached value, keeps the staged document, and the next seq is fresh" do
      conv = Storage.create_conversation!()
      DeferredFlusher.stage_deferred("conversation", conv.id, "pi.live", %{"status" => "staged"})
      counter = Storage.current_seq()

      assert_raise RuntimeError, "boom", fn ->
        Storage.commit(
          fn seq ->
            {:ok, _} = Doc.put_doc("conversation", conv.id, "pi.inbox", %{"queued" => [1]}, seq)
            raise "boom"
          end,
          drain: {:conversation, conv.id}
        )
      end

      assert Storage.current_seq() == counter
      assert Doc.snapshot("conversation", conv.id, "pi.inbox") == %{"queued" => []}
      assert Doc.snapshot("conversation", conv.id, "pi.live") == %{"status" => "staged"}

      assert [{{"conversation", _, "pi.live", ""}, %{"status" => "staged"}}] =
               :ets.tab2list(:super_pi_deferred_pending)

      entry = Storage.append_entry!(conv.id, "pi.message", %{"role" => "user", "content" => []})
      assert entry.seq > counter
      assert Doc.snapshot("conversation", conv.id, "pi.live") == %{"status" => "staged"}
      assert :ets.tab2list(:super_pi_deferred_pending) == []
      assert SuperPi.Durable.Invariants.check() == []
    end
  end

  describe "a commit inside a commit that rolls back (7.13)" do
    test "the cache keeps nothing that the inner commit wrote" do
      conv = Storage.create_conversation!()

      assert_raise RuntimeError, "boom", fn ->
        Storage.commit(fn _seq ->
          Storage.commit(fn seq ->
            Doc.put_doc("conversation", conv.id, "pi.inbox", %{"queued" => [1]}, seq)
          end)

          assert Doc.snapshot("conversation", conv.id, "pi.inbox") == %{"queued" => [1]}
          raise "boom"
        end)
      end

      assert Doc.snapshot("conversation", conv.id, "pi.inbox") == %{"queued" => []}
    end
  end

  describe "Property-Based Tests: Storage, Rewindable Documents, Forks, and DeferredFlusher" do
    property "monotonic Seq strictly increases across arbitrary interleaved operations" do
      check all(
              ops <-
                list_of(
                  member_of([:append_entry, :configure_agent, :stage_deferred]),
                  min_length: 3,
                  max_length: 12
                ),
              max_runs: 20
            ) do
        conv = Storage.create_conversation!(agent: %{"model" => "sonnet"})

        seqs =
          Enum.reduce(ops, [conv.created_seq], fn
            :append_entry, acc ->
              e = Storage.append_entry!(conv.id, "pi.message", %{"text" => "msg"})
              [e.seq | acc]

            :configure_agent, acc ->
              Storage.configure_agent!(conv.id, %{"step" => length(acc)})
              [Storage.current_seq() | acc]

            :stage_deferred, acc ->
              DeferredFlusher.stage_deferred("conversation", conv.id, "pi.live", %{
                "tokens" => length(acc)
              })

              acc
          end)
          |> Enum.reverse()

        assert seqs == Enum.sort(seqs)
        assert seqs == Enum.uniq(seqs)
      end
    end

    property "snapshot_as_of reconstructs exact historical document state across Jsonpatch deltas and checkpoints" do
      check all(
              steps <-
                list_of(
                  fixed_map(%{
                    model: member_of(["sonnet", "opus", "haiku", "gemini-pro"]),
                    thinking: member_of(["low", "medium", "high"]),
                    tools:
                      list_of(member_of(["read", "write", "edit", "bash", "grep"]), max_length: 4)
                  }),
                  min_length: 2,
                  max_length: 10
                ),
              max_runs: 25
            ) do
        conv = Storage.create_conversation!(agent: %{})

        history =
          steps
          |> Enum.with_index(1)
          |> Enum.map(fn {cfg, idx} ->
            expected = %{
              "model" => cfg.model,
              "thinking" => cfg.thinking,
              "tools" => Enum.uniq(cfg.tools),
              "turn" => idx
            }

            Storage.configure_agent!(conv.id, expected)
            entry = Storage.append_entry!(conv.id, "pi.message", %{"idx" => idx})
            {entry.seq, entry.id, expected}
          end)

        # Wipe ETS cache to force Ecto base + Jsonpatch delta replay
        :ets.delete_all_objects(:super_pi_doc_cache)

        for {seq, _entry_id, expected} <- history do
          assert Doc.snapshot_as_of(conv.id, "pi.agent", seq) == expected
        end

        # Fork at the midpoint entry and verify asOf inheritance + ancestral lookup
        {mid_seq, mid_entry_id, mid_expected} = Enum.at(history, div(length(history), 2))
        fork = Storage.fork_conversation!(conv.id, mid_entry_id)

        assert Doc.snapshot("conversation", fork.id, "pi.agent") == mid_expected
        assert Doc.snapshot_as_of(fork.id, "pi.agent", mid_seq) == mid_expected

        parent_uuid = Doc.snapshot("conversation", conv.id, "pi.provider")["sessionId"]
        fork_uuid = Doc.snapshot("conversation", fork.id, "pi.provider")["sessionId"]
        assert parent_uuid != fork_uuid
      end
    end

    property "DeferredFlusher coalesces rapid 100ms ETS bursts and persists latest state on next durable commit" do
      check all(
              partials <-
                list_of(string(:alphanumeric, min_length: 1, max_length: 30),
                  min_length: 2,
                  max_length: 15
                ),
              max_runs: 25
            ) do
        conv = Storage.create_conversation!()

        Enum.each(partials, fn chunk ->
          DeferredFlusher.stage_deferred("conversation", conv.id, "pi.live", %{
            "status" => "streaming",
            "partialText" => chunk
          })
        end)

        expected_last = %{
          "status" => "streaming",
          "partialText" => List.last(partials)
        }

        assert Doc.snapshot("conversation", conv.id, "pi.live") == expected_last
        assert DeferredFlusher.pending_count() == 1

        # Next immediate commit flushes pending deferred state atomically
        _entry = Storage.append_entry!(conv.id, "pi.message", %{"done" => true})
        assert DeferredFlusher.pending_count() == 0

        :ets.delete_all_objects(:super_pi_doc_cache)
        assert Doc.snapshot("conversation", conv.id, "pi.live") == expected_last
      end
    end
  end

  describe "seq allocation" do
    test "transition_task allocates a distinct updated_seq per transition" do
      conv = Storage.create_conversation!()
      {:ok, a} = TaskEngine.create_task(conv.id, "pi.generation")
      {:ok, b} = TaskEngine.create_task(conv.id, "pi.generation")

      {:ok, a_running} = TaskEngine.start_task(a.id)
      {:ok, b_running} = TaskEngine.start_task(b.id)

      refute a_running.updated_seq == b_running.updated_seq,
             "two transitions share updated_seq #{a_running.updated_seq}"
    end

    test "next_seq! never returns a value already used as a task updated_seq" do
      conv = Storage.create_conversation!()
      {:ok, task} = TaskEngine.create_task(conv.id, "pi.generation")
      {:ok, running} = TaskEngine.start_task(task.id)

      assert Storage.next_seq!() > running.updated_seq,
             "transition_task used current_seq + 1 without incrementing the counter"
    end

    test "the migration seeds the global_seq row" do
      %{rows: [[count]]} =
        Repo.query!("SELECT count(*) FROM record_ids WHERE name = 'global_seq'")

      assert count == 1,
             "next_seq! relies on an INSERT-on-first-use fallback that races on Postgres"
    end
  end

  # Runs `fun`; returns {:ok, value} or {:raised, exception}.
  defp attempt(fun) do
    {:ok, fun.()}
  rescue
    e -> {:raised, e}
  end

  # Returns :accepted or :rejected for a DB write that a constraint should reject.
  defp insert_outcome(fun) do
    fun.()
    :accepted
  rescue
    _ -> :rejected
  end

  defp config_dir, do: Path.expand("../../../config", __DIR__)

  describe "schema constraints" do
    # These tests insert rows with seqs that the counter never issued.
    @describetag invariants: false

    defp new_doc!(attrs \\ %{}) do
      %Document{}
      |> Document.changeset(
        Map.merge(
          %{
            kind: "k.unique",
            key: "",
            scope_kind: "conversation",
            scope_id: 77,
            history_policy: "latest",
            fork_policy: "initial",
            created_seq: 1
          },
          attrs
        )
      )
      |> Repo.insert!()
    end

    test "two active documents with the same (scope_kind, scope_id, kind, key) are rejected" do
      new_doc!()
      assert :rejected == insert_outcome(fn -> new_doc!() end)
    end

    test "two revisions of one document with the same seq are rejected" do
      doc = new_doc!()

      rev = fn ->
        %DocumentRevision{}
        |> DocumentRevision.changeset(%{
          document_id: doc.id,
          seq: 5,
          version: 1,
          is_checkpoint_base: true,
          value: %{}
        })
        |> Repo.insert!()
      end

      rev.()
      assert :rejected == insert_outcome(rev)
    end

    test "two entries of one conversation with the same seq are rejected" do
      conv = Storage.create_conversation!()

      entry = fn ->
        %Entry{}
        |> Entry.changeset(%{conversation_id: conv.id, seq: 9_000, kind: "pi.message", data: %{}})
        |> Repo.insert!()
      end

      entry.()
      assert :rejected == insert_outcome(entry)
    end

    test "entries.head_entry_id must reference an existing entry" do
      conv = Storage.create_conversation!()

      assert :rejected ==
               insert_outcome(fn ->
                 %Entry{}
                 |> Entry.changeset(%{
                   conversation_id: conv.id,
                   seq: 9_001,
                   kind: "k",
                   head_entry_id: 999_999,
                   data: %{}
                 })
                 |> Repo.insert!()
               end)
    end

    test "conversations.parent_entry_id must reference an existing entry" do
      assert :rejected ==
               insert_outcome(fn ->
                 %Conversation{}
                 |> Conversation.changeset(%{
                   parent_entry_id: 999_999,
                   owner_kind: "ownerless",
                   created_seq: 1
                 })
                 |> Repo.insert!()
               end)
    end

    test "conversations.owner_task_id must reference an existing task" do
      assert :rejected ==
               insert_outcome(fn ->
                 %Conversation{}
                 |> Conversation.changeset(%{
                   owner_task_id: 999_999,
                   owner_kind: "task",
                   created_seq: 1
                 })
                 |> Repo.insert!()
               end)
    end
  end

  describe "fork_conversation!" do
    test "forking at an entry that belongs to another conversation is rejected" do
      a = Storage.create_conversation!()
      b = Storage.create_conversation!()
      foreign = Storage.append_entry!(b.id, "pi.message", %{"role" => "user", "content" => "x"})

      result = attempt(fn -> Storage.fork_conversation!(a.id, foreign.id) end)

      refute match?({:ok, %Conversation{}}, result),
             "fork created from a foreign conversation's entry"
    end
  end

  describe "SQLite and Oban configuration" do
    test "sum of Oban queue limits does not exceed the SQLite pool size" do
      cfg = Config.Reader.read!(Path.join(config_dir(), "config.exs"), env: :dev, target: :host)
      limits = cfg |> get_in([:super_pi, Oban, :queues]) |> Keyword.values() |> Enum.sum()
      pool = get_in(cfg, [:super_pi, SuperPi.Repo.SQLite, :pool_size])

      assert limits <= pool, "queue limits sum to #{limits}, pool_size is #{pool}"
    end

    test "SQLite repo defaults to immediate transactions" do
      cfg = Config.Reader.read!(Path.join(config_dir(), "config.exs"), env: :dev, target: :host)

      assert get_in(cfg, [:super_pi, SuperPi.Repo.SQLite, :default_transaction_mode]) ==
               :immediate,
             "deferred read-then-write transactions can hit SQLITE_BUSY"
    end

    test ".gitignore covers SQLite journal files" do
      root = Path.expand("../../..", __DIR__)

      for f <- ["priv/x.db-journal", "priv/x.db-shm", "priv/x.db-wal"] do
        {_, code} = System.cmd("git", ["check-ignore", "-q", f], cd: root)
        assert code == 0, "#{f} is not ignored"
      end
    end
  end
end
