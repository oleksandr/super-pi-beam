defmodule SuperPi.Durable.Storage do
  @moduledoc """
  Transactional durable storage engine (`SuperPi.Durable.Storage`) implementing:
  - Monotonic sequence numbers (`Seq`)
  - Conversation creation (with reserved `ROOT_CONVERSATION_ID = 1`) and atomic built-in documents
  - Conversation forking at any visible entry with `asOf` rewind of `pi.agent` and fresh `pi.provider` UUIDv7
  - Entry appending with `head` markers and `ContextEdit` operations
  """

  require Logger

  alias SuperPi.Repo
  import Ecto.Query, only: [from: 2, lock: 2]

  alias SuperPi.Durable.{DeferredFlusher, Doc, Lease}
  alias SuperPi.Durable.Schemas.{Conversation, Entry}
  alias SuperPi.Durable.Schemas.Task, as: TaskSchema

  @root_conversation_id 1

  def root_conversation_id, do: @root_conversation_id

  @typedoc "Which pending deferred documents a commit writes: all, none, or those of one conversation."
  @type drain :: :all | :none | {:conversation, integer()}

  @doc """
  Executes a durable commit, first draining pending deferred updates (`REQ-DUR-05`)
  and allocating a monotonic `seq` number.

  Option `:drain` selects the pending deferred documents that this commit writes:

    * `{:conversation, id}` drains only the documents of that conversation. A writer of one
      conversation must not pay for the staged documents of the others. The periodic
      `DeferredFlusher` tick persists those.
    * `:none` drains nothing.
    * `:all` (the default, for a caller that has no conversation) drains every pending document.

  A commit that drains nothing takes no extra `seq`.
  """
  @spec commit((integer() -> result), [{:drain, drain()}]) :: result | {:error, term()}
        when result: var
  def commit(fun, commit_opts \\ []) when is_function(fun, 1) do
    opts = tx_opts()

    # `nil` for an outermost commit. A commit inside another one belongs to the outer transaction:
    # it keeps the outer cache keys, drains nothing, and leaves the broadcast to the outer commit.
    outer_keys = Process.get(:super_pi_tx_doc_keys)
    outer_writes = Process.get(:super_pi_tx_cache_writes)

    items_to_drain =
      if outer_keys, do: [], else: pending_items(Keyword.get(commit_opts, :drain, :all))

    Process.put(:super_pi_tx_doc_keys, [])
    Process.put(:super_pi_tx_cache_writes, outer_writes || %{})

    try do
      Repo.transaction(fn -> run_commit_tx(fun, items_to_drain) end, opts)
    rescue
      e ->
        discard_tx_cache(items_to_drain, outer_keys, outer_writes)
        reraise e, __STACKTRACE__
    catch
      kind, reason ->
        discard_tx_cache(items_to_drain, outer_keys, outer_writes)
        :erlang.raise(kind, reason, __STACKTRACE__)
    else
      {:ok, res} ->
        finalize_commit(items_to_drain, outer_keys)
        res

      {:error, reason} ->
        discard_tx_cache(items_to_drain, outer_keys, outer_writes)
        {:error, reason}
    end
  end

  defp run_commit_tx(fun, items_to_drain) do
    # Drained documents get their own seq: `fun` may write the same
    # document, and (document_id, seq) is unique.
    drain_seq = if items_to_drain == [], do: nil, else: next_seq!()
    seq = next_seq!()

    Enum.each(items_to_drain, fn {{scope_kind, scope_id, kind, key}, value} ->
      Doc.put_doc(scope_kind, scope_id, kind, value, drain_seq, key: key)
    end)

    fun.(seq)
  end

  defp finalize_commit(items_to_drain, outer_keys) do
    keys = Process.get(:super_pi_tx_doc_keys, [])
    writes = Process.get(:super_pi_tx_cache_writes, %{})

    if outer_keys do
      # The outer transaction decides: it drops these keys when it rolls back, and tells the
      # other nodes when it commits.
      Process.put(:super_pi_tx_doc_keys, keys ++ outer_keys)
      Process.put(:super_pi_tx_cache_writes, writes)
    else
      # Publish committed cache entries only after the transaction has committed, preventing
      # concurrent readers from observing uncommitted (dirty) writes.
      Doc.commit_tx_cache(writes)

      Enum.each(items_to_drain, fn {key, val} ->
        case :ets.lookup(:super_pi_deferred_pending, key) do
          [{^key, ^val}] -> :ets.delete(:super_pi_deferred_pending, key)
          _ -> :ok
        end
      end)

      # The commit is done, so other nodes may now drop their cached copies.
      SuperPi.Durable.DocCache.broadcast(keys)
      Process.delete(:super_pi_tx_doc_keys)
      Process.delete(:super_pi_tx_cache_writes)
    end
  end

  # A rolled-back transaction kept its cache writes in the process dictionary, so `:super_pi_doc_cache`
  # was never polluted. Restore any outer transaction state and re-pin drained overlays.
  defp discard_tx_cache(drained, outer_keys, outer_writes) do
    if outer_keys do
      Process.put(:super_pi_tx_doc_keys, outer_keys)
      Process.put(:super_pi_tx_cache_writes, outer_writes || %{})
    else
      Process.delete(:super_pi_tx_doc_keys)
      Process.delete(:super_pi_tx_cache_writes)
    end

    Enum.each(drained, fn {{scope_kind, scope_id, kind, doc_key} = key, _value} ->
      with [{_, current}] <- :ets.lookup(:super_pi_deferred_pending, key) do
        Doc.put_ets_overlay(scope_kind, scope_id, kind, current, 0, doc_key)
      end
    end)
  end

  defp pending_items(drain) do
    DeferredFlusher.ensure_pending_ets!()

    case drain do
      :all ->
        :ets.tab2list(:super_pi_deferred_pending)

      :none ->
        []

      {:conversation, id} ->
        :ets.match_object(:super_pi_deferred_pending, {{"conversation", id, :_, :_}, :_})
    end
  end

  @doc """
  Options for `Repo.transaction/2`. SQLite takes the write lock up front
  (`BEGIN IMMEDIATE`) so a read-then-write transaction cannot lose a race.
  """
  def tx_opts do
    case Application.get_env(:super_pi, :storage_backend, :sqlite) do
      :sqlite ->
        [mode: :immediate]

      :postgres ->
        []

      other ->
        raise ArgumentError,
              "unknown :storage_backend #{inspect(other)}, expected :sqlite or :postgres"
    end
  end

  @doc "True when the backend supports `SELECT ... FOR UPDATE`."
  def row_locks?, do: Application.get_env(:super_pi, :storage_backend, :sqlite) != :sqlite

  @doc """
  Allocates and returns the next monotonic sequence number (`Seq`).

  One atomic upsert, valid on SQLite and PostgreSQL. The row lock held until
  commit serializes concurrent allocators.
  """
  def next_seq! do
    %{rows: [[next]]} =
      Repo.query!("""
      INSERT INTO record_ids (name, seq) VALUES ('global_seq', 1)
      ON CONFLICT (name) DO UPDATE SET seq = record_ids.seq + 1
      RETURNING seq
      """)

    next
  end

  def current_seq do
    case Repo.query!("SELECT seq FROM record_ids WHERE name = 'global_seq'").rows do
      [[current]] -> current
      _ -> 0
    end
  rescue
    e ->
      Logger.warning("current_seq failed, returning 0: #{Exception.message(e)}")
      0
  end

  @doc """
  The most recently created top-level conversation (no owning task), or `nil`.
  Used by `--continue`.
  """
  def latest_conversation do
    import Ecto.Query

    Repo.one(
      from(c in Conversation,
        where: is_nil(c.owner_task_id) and is_nil(c.parent_conversation_id),
        order_by: [desc: c.id],
        limit: 1
      )
    )
  end

  @doc """
  Opens or lazily creates the root conversation (`id = 1`) with its 5 built-in documents (`spec.md` §2.5).
  """
  def ensure_root_conversation!(agent_config \\ %{}) do
    case Repo.get(Conversation, @root_conversation_id) do
      %Conversation{} = existing ->
        existing

      nil ->
        create_conversation!(
          owner_kind: "ownerless",
          agent: agent_config,
          id: @root_conversation_id
        )
    end
  end

  @doc """
  Atomically creates a conversation and initializes its 5 built-in documents:
  `pi.agent`, `pi.provider` (UUIDv7), `pi.live`, `pi.inbox`, and `pi.usage`.
  """
  def create_conversation!(opts \\ []) do
    owner_kind = Keyword.get(opts, :owner_kind, "ownerless")
    owner_task_id = Keyword.get(opts, :owner_task_id)
    parent_conversation_id = Keyword.get(opts, :parent_conversation_id)
    parent_entry_id = Keyword.get(opts, :parent_entry_id)
    agent_override = Keyword.get(opts, :agent, %{})
    explicit_id = Keyword.get(opts, :id)

    commit(
      fn seq ->
        attrs = %{
          owner_kind: owner_kind,
          owner_task_id: owner_task_id,
          parent_conversation_id: parent_conversation_id,
          parent_entry_id: parent_entry_id,
          created_seq: seq
        }

        attrs = if explicit_id, do: Map.put(attrs, :id, explicit_id), else: attrs

        conv =
          %Conversation{}
          |> Conversation.changeset(attrs)
          |> Repo.insert!()

        init_builtin_docs!(conv.id, agent_override, seq)
        put_owner(conv.id, Keyword.get(opts, :owner), seq)
        conv
      end,
      drain: if(explicit_id, do: {:conversation, explicit_id}, else: :none)
    )
  end

  # `pi.owner` is written in the commit that creates the conversation, so a crash cannot leave an
  # unowned conversation that `"anonymous"` could claim.
  defp put_owner(_conv_id, nil, _seq), do: :ok

  defp put_owner(conv_id, owner, seq) when is_binary(owner) do
    Doc.put_doc("conversation", conv_id, "pi.owner", %{"principal" => owner}, seq)
    :ok
  end

  @doc """
  Atomically forks `parent_conversation_id` at `at_entry_id` (`spec.md` §2.5, §3.7):
  - Copies `pi.agent` `asOf` the target entry's commit `seq`
  - Mints a fresh `pi.provider` UUIDv7 (forks never copy parent's provider UUID)
  - Initializes fresh `pi.live`, `pi.inbox`, and `pi.usage` documents
  """
  def fork_conversation!(parent_conversation_id, at_entry_id, opts \\ []) do
    owner_kind = Keyword.get(opts, :owner_kind, "ownerless")
    owner_task_id = Keyword.get(opts, :owner_task_id)
    agent_override = Keyword.get(opts, :agent, %{})

    commit(
      fn seq ->
        target_entry = Repo.get!(Entry, at_entry_id)

        if target_entry.conversation_id != parent_conversation_id do
          Repo.active_repo().rollback(:foreign_entry)
        end

        as_of_agent =
          Doc.snapshot_as_of(parent_conversation_id, "pi.agent", target_entry.seq) || %{}

        merged_agent = Map.merge(as_of_agent, agent_override)

        conv =
          %Conversation{}
          |> Conversation.changeset(%{
            parent_conversation_id: parent_conversation_id,
            parent_entry_id: at_entry_id,
            owner_kind: owner_kind,
            owner_task_id: owner_task_id,
            created_seq: seq
          })
          |> Repo.insert!()

        init_builtin_docs!(conv.id, merged_agent, seq)
        put_owner(conv.id, Keyword.get(opts, :owner), seq)
        conv
      end,
      drain: {:conversation, parent_conversation_id}
    )
  end

  @doc """
  Appends an immutable entry to `conversation_id`.
  Supports `head_entry_id: :self` (used by `pi.reset`) or an explicit integer `EntryId` (used by `pi.compaction`).

  A process that holds the lease of the conversation's task (`SuperPi.Durable.Lease`) appends
  only while the lease token matches the task row. When it does not, nothing is written and the
  process exits with reason `:fenced`.
  """
  def append_entry!(conversation_id, kind, data, opts \\ []) when is_map(data) do
    head_opt = Keyword.get(opts, :head_entry_id)
    edits = Keyword.get(opts, :edits, [])

    case do_append_entry(conversation_id, kind, data, head_opt, edits) do
      {:error, {:fenced, task_id}} -> Lease.fenced!(task_id, :entry)
      result -> result
    end
  end

  defp do_append_entry(conversation_id, kind, data, head_opt, edits) do
    commit(fn seq -> insert_entry!(conversation_id, seq, kind, data, head_opt, edits) end,
      drain: {:conversation, conversation_id}
    )
  end

  @doc """
  Inserts an entry inside a transaction that the caller opened with `commit/1`, with the `seq`
  that `commit/1` passed. `SuperPi.Durable.Submissions` uses it to store a user entry, a task and
  a submission in one transaction. Rolls back with `{:fenced, task_id}` when the lease of the
  calling process is lost.
  """
  @spec insert_entry!(integer(), integer(), String.t(), map(), term(), list()) :: Entry.t()
  def insert_entry!(conversation_id, seq, kind, data, head_opt \\ nil, edits \\ []) do
    # After the seq, before any write: the task row lock is taken in the same order as in
    # `TaskEngine`, and it holds until commit, so a takeover cannot slip in before the insert.
    assert_lease!(conversation_id)

    entry =
      %Entry{}
      |> Entry.changeset(%{
        conversation_id: conversation_id,
        seq: seq,
        kind: kind,
        head_entry_id: if(is_integer(head_opt), do: head_opt, else: nil),
        edits: %{"items" => edits},
        data: data
      })
      |> Repo.insert!()

    if head_opt == :self do
      entry
      |> Entry.changeset(%{head_entry_id: entry.id})
      |> Repo.update!()
    else
      entry
    end
  end

  defp assert_lease!(conversation_id) do
    case Lease.current(conversation_id) do
      nil ->
        :ok

      {task_id, token} ->
        query =
          from(t in TaskSchema, where: t.id == ^task_id and t.lease == ^token, select: t.id)

        query = if row_locks?(), do: lock(query, "FOR UPDATE"), else: query

        if is_nil(Repo.one(query)), do: Repo.active_repo().rollback({:fenced, task_id})
        :ok
    end
  end

  @doc """
  Updates the conversation's `pi.agent` rewindable document (`Conversation.configure()`).

  `changes` is a map of keys to set (a `nil` value deletes the key), or a function that takes the
  current document and returns such a map. The function runs inside the transaction on the
  document just read from the database, so a concurrent update cannot be lost. It writes nothing
  when the result equals the current document.
  """
  def configure_agent!(conversation_id, changes)
      when is_map(changes) or is_function(changes, 1) do
    before = Doc.snapshot("conversation", conversation_id, "pi.agent") || %{}

    updated =
      commit(
        fn seq ->
          # Read the database, not the cache: another node may have written the document.
          current = Doc.snapshot_for_update("conversation", conversation_id, "pi.agent") || %{}
          computed? = is_function(changes, 1)
          changes = if computed?, do: changes.(current), else: changes

          updated =
            Enum.reduce(changes, current, fn
              {k, nil}, acc -> Map.delete(acc, to_string(k))
              {k, v}, acc -> Map.put(acc, to_string(k), v)
            end)
            |> SuperPi.ExecutionMode.enforce_policy()

          if computed? and updated == current do
            current
          else
            {:ok, val} = Doc.put_doc("conversation", conversation_id, "pi.agent", updated, seq)
            val
          end
        end,
        drain: {:conversation, conversation_id}
      )

    # `mode_changed` tells a watcher that the permission mode moved (a client switched it, or a
    # handoff did), so a mode picker can follow.
    if is_binary(updated["executionMode"]) and
         (updated["executionMode"] != before["executionMode"] or
            updated["maxExecutionMode"] != before["maxExecutionMode"] or
            updated["sessionMode"] != before["sessionMode"]) do
      SuperPi.Event.publish(
        SuperPi.Event.mode_changed(
          conversation_id,
          updated["executionMode"],
          updated["maxExecutionMode"],
          updated["sessionMode"]
        )
      )
    end

    updated
  end

  defp init_builtin_docs!(conv_id, initial_agent, seq) do
    Doc.put_doc("conversation", conv_id, "pi.agent", initial_agent, seq)
    Doc.put_doc("conversation", conv_id, "pi.provider", %{"sessionId" => SuperPi.Id.uuid7()}, seq)
    Doc.put_doc("conversation", conv_id, "pi.live", %{"status" => "idle"}, seq)
    Doc.put_doc("conversation", conv_id, "pi.inbox", %{"queued" => []}, seq)

    Doc.put_doc(
      "conversation",
      conv_id,
      "pi.usage",
      %{"inputTokens" => 0, "outputTokens" => 0, "costUsd" => 0.0},
      seq
    )
  end
end
