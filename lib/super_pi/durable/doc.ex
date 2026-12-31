defmodule SuperPi.Durable.Doc do
  @moduledoc """
  Scoped JSON document manager supporting `latest` and `rewindable` (`fork: "as_of"`) policies.

  Rewindable documents store base snapshots and RFC 6902 (`Jsonpatch`) operational deltas
  stamped with the commit `seq`, enabling exact historical reconstruction on conversation fork
  via `snapshot_as_of/3`. Active snapshots are cached in `:ets` (`:super_pi_doc_cache`).
  """

  import Ecto.Query
  alias SuperPi.Clock
  alias SuperPi.Repo
  alias SuperPi.Durable.Schemas.{Conversation, Document, DocumentRevision}

  @ets_table :super_pi_doc_cache
  @ets_entries_max 10_000
  @max_deltas_before_checkpoint 16

  @builtin_specs %{
    "pi.agent" => %{
      scope_kind: "conversation",
      history_policy: "rewindable",
      fork_policy: "as_of",
      checkpoint_every: 4
    },
    "pi.provider" => %{
      scope_kind: "conversation",
      history_policy: "latest",
      fork_policy: "initial",
      checkpoint_every: 1
    },
    "pi.live" => %{
      scope_kind: "conversation",
      history_policy: "latest",
      fork_policy: "initial",
      checkpoint_every: 8
    },
    "pi.inbox" => %{
      scope_kind: "conversation",
      history_policy: "latest",
      fork_policy: "initial",
      checkpoint_every: 4
    },
    "pi.usage" => %{
      scope_kind: "conversation",
      history_policy: "latest",
      fork_policy: "initial",
      checkpoint_every: 8
    },
    # Digest of the Memory plugin's index, one document per memory scope (the `key`). It is not
    # conversation-scoped, so a fork never copies it. Notes live in the `memories` table.
    "pi.memory_index" => %{
      scope_kind: "memory",
      history_policy: "latest",
      fork_policy: "current",
      checkpoint_every: 1
    }
  }

  def ensure_ets! do
    case :ets.whereis(@ets_table) do
      :undefined ->
        :ets.new(@ets_table, [
          :named_table,
          :public,
          :set,
          read_concurrency: true,
          write_concurrency: true
        ])

      _tid ->
        @ets_table
    end
  end

  def builtin_spec(kind), do: Map.get(@builtin_specs, kind)

  @doc """
  Creates or updates a scoped document at `seq` and caches the new immutable snapshot in ETS.
  """
  def put_doc(scope_kind, scope_id, kind, new_value, seq, opts \\ []) when is_map(new_value) do
    ensure_ets!()
    key = Keyword.get(opts, :key, "")
    spec = Map.get(@builtin_specs, kind, %{})
    history_policy = Keyword.get(opts, :history_policy, Map.get(spec, :history_policy, "latest"))
    fork_policy = Keyword.get(opts, :fork_policy, Map.get(spec, :fork_policy, "current"))

    checkpoint_every =
      Keyword.get(
        opts,
        :checkpoint_every,
        Map.get(spec, :checkpoint_every, @max_deltas_before_checkpoint)
      )

    doc =
      find_or_create_doc!(scope_kind, scope_id, kind, key, history_policy, fork_policy, seq)

    insert_revision!(doc, new_value, seq, checkpoint_every)
    if doc.history_policy == "latest", do: prune_latest_revisions!(doc.id)
    record_tx_cache({scope_kind, scope_id, kind, key}, new_value, seq)
    {:ok, new_value}
  end

  defp find_or_create_doc!(scope_kind, scope_id, kind, key, history_policy, fork_policy, seq) do
    case find_active_doc(scope_kind, scope_id, kind, key) do
      nil ->
        %Document{}
        |> Document.changeset(%{
          kind: kind,
          key: key,
          scope_kind: scope_kind,
          scope_id: scope_id,
          history_policy: history_policy,
          fork_policy: fork_policy,
          created_seq: seq
        })
        |> Repo.insert!()

      existing ->
        existing
    end
  end

  defp insert_revision!(doc, new_value, seq, checkpoint_every) do
    {is_base, ops} =
      if doc.history_policy == "latest" do
        {true, []}
      else
        {prev_value, deltas_since_base} = reconstruct_doc_value(doc.id, nil)
        base? = prev_value == nil or deltas_since_base + 1 >= checkpoint_every
        {base?, if(base?, do: [], else: compute_ops(prev_value, new_value))}
      end

    %DocumentRevision{}
    |> DocumentRevision.changeset(%{
      document_id: doc.id,
      seq: seq,
      version: 1,
      is_checkpoint_base: is_base,
      value: if(is_base, do: new_value, else: nil),
      ops: %{"ops" => ops}
    })
    |> Repo.insert!()
  end

  defp prune_latest_revisions!(doc_id) do
    rev_ids =
      Repo.all(
        from(r in DocumentRevision,
          where: r.document_id == ^doc_id,
          order_by: [desc: r.seq],
          select: r.id
        )
      )

    case Enum.drop(rev_ids, 2) do
      [] -> :ok
      old_ids -> Repo.delete_all(from(r in DocumentRevision, where: r.id in ^old_ids))
    end
  end

  defp record_tx_cache(cache_key, new_value, seq) do
    if keys = Process.get(:super_pi_tx_doc_keys) do
      Process.put(:super_pi_tx_doc_keys, [cache_key | keys])
    end

    case Process.get(:super_pi_tx_cache_writes) do
      %{} = tx_writes ->
        Process.put(:super_pi_tx_cache_writes, Map.put(tx_writes, cache_key, {new_value, seq}))

      nil ->
        cache_put(cache_key, new_value, seq)
    end
  end

  @doc """
  Writes a fast in-memory ETS overlay for deferred commits (`100ms` streaming updates).
  """
  def put_ets_overlay(scope_kind, scope_id, kind, value, seq, key \\ "") do
    ensure_ets!()
    # Staged value: authoritative on this node until it is flushed, so it never expires.
    cache_put({scope_kind, scope_id, kind, key}, value, seq, :pinned)
    :ok
  end

  # --- Cache ---
  #
  # Entries are `{key, value, seq, cached_at}`. Another node can write a document, so on a
  # cluster the cache is also invalidated by message (`SuperPi.Durable.DocCache`) and an entry
  # expires after `doc_cache_ttl_ms` (default 5 s when nodes are connected, never on one node). The
  # TTL bounds the damage of a read that races an invalidation.

  defp cache_put(key, value, seq, cached_at \\ nil) do
    maybe_evict_cache(key)
    :ets.insert(@ets_table, {key, value, seq, cached_at || Clock.monotonic_ms()})
  end

  defp maybe_evict_cache(key) do
    cap = SuperPi.Config.get(:doc_ets_entries_max, @ets_entries_max)

    if is_integer(cap) and cap > 0 and not :ets.member(@ets_table, key) and
         :ets.info(@ets_table, :size) >= cap do
      evict_unpinned_batch(cap)
    end
  end

  defp evict_unpinned_batch(cap) do
    size = :ets.info(@ets_table, :size)
    overflow = max(size - cap + 1, 1)
    batch_size = max(overflow, div(cap, 10))
    match_spec = [{{:"$1", :_, :_, :"$2"}, [{:is_integer, :"$2"}], [:"$1"]}]

    case :ets.select(@ets_table, match_spec, batch_size) do
      {keys, _continuation} ->
        Enum.each(keys, &:ets.delete(@ets_table, &1))

      :"$end_of_table" ->
        :ok
    end
  end

  defp cache_get(key) do
    case :ets.lookup(@ets_table, key) do
      [{_, value, _seq, :pinned}] ->
        {:ok, value}

      [{_, value, _seq, cached_at}] ->
        case ttl() do
          :infinity ->
            {:ok, value}

          ttl_ms ->
            if Clock.monotonic_ms() - cached_at < ttl_ms do
              {:ok, value}
            else
              :ets.delete(@ets_table, key)
              :miss
            end
        end

      [] ->
        :miss
    end
  end

  defp ttl do
    case SuperPi.Config.get(:doc_cache_ttl_ms, :auto) do
      :auto -> if Node.list() == [], do: :infinity, else: 5_000
      other -> other
    end
  end

  @doc false
  def commit_tx_cache(tx_writes) when is_map(tx_writes) do
    ensure_ets!()

    Enum.each(tx_writes, fn {cache_key, {value, seq}} ->
      cache_put(cache_key, value, seq)
    end)

    :ok
  end

  @doc "Removes cache entries (another node wrote these documents)."
  def cache_invalidate(keys) when is_list(keys) do
    ensure_ets!()
    Enum.each(keys, &:ets.delete(@ets_table, &1))
    :ok
  end

  @doc """
  Reads the latest value of a document from the database, never from the cache, and (on
  PostgreSQL) locks its row until the transaction ends. Use it for a read-modify-write inside
  `SuperPi.Durable.Storage.commit/1`: a cached copy may be older than what another node wrote.
  """
  def snapshot_for_update(scope_kind, scope_id, kind, key \\ "") do
    query =
      from(d in Document,
        where:
          d.scope_kind == ^scope_kind and d.scope_id == ^scope_id and d.kind == ^kind and
            d.key == ^key and
            is_nil(d.retired_seq),
        order_by: [desc: d.id],
        limit: 1
      )

    query = if SuperPi.Durable.Storage.row_locks?(), do: lock(query, "FOR UPDATE"), else: query

    case Repo.one(query) do
      nil ->
        nil

      doc ->
        {val, _} = reconstruct_doc_value(doc.id, nil)
        val
    end
  end

  @doc """
  Reads the latest snapshot of a document, checking ETS first before reconstructing from Ecto.
  """
  def snapshot(scope_kind, scope_id, kind, key \\ "") do
    ensure_ets!()
    cache_key = {scope_kind, scope_id, kind, key}

    case tx_cache_get(cache_key) do
      {:ok, value} ->
        value

      :miss ->
        case cache_get(cache_key) do
          {:ok, value} ->
            value

          :miss ->
            case find_active_doc(scope_kind, scope_id, kind, key) do
              nil ->
                nil

              doc ->
                {val, _count} = reconstruct_doc_value(doc.id, nil)
                if val != nil, do: cache_put(cache_key, val, doc.created_seq)
                val
            end
        end
    end
  end

  defp tx_cache_get(cache_key) do
    case Process.get(:super_pi_tx_cache_writes) do
      %{^cache_key => {value, _seq}} -> {:ok, value}
      _ -> :miss
    end
  end

  @doc """
  Reconstructs a rewindable conversation document (`pi.agent`) as of `at_seq`, walking
  conversation fork ancestry when `at_seq` predates the fork point (`spec.md` §3.3).
  """
  def snapshot_as_of(conversation_id, kind, at_seq, key \\ "") when is_integer(at_seq) do
    {owner_conv_id, effective_seq} = resolve_ancestor_conversation_at_seq(conversation_id, at_seq)

    query =
      from(d in Document,
        where:
          d.scope_kind == "conversation" and
            d.scope_id == ^owner_conv_id and
            d.kind == ^kind and
            d.key == ^key and
            d.created_seq <= ^effective_seq and
            (is_nil(d.retired_seq) or d.retired_seq > ^effective_seq),
        order_by: [desc: d.created_seq],
        limit: 1
      )

    case Repo.one(query) do
      nil ->
        nil

      doc ->
        {val, _} = reconstruct_doc_value(doc.id, effective_seq)
        val
    end
  end

  @ancestry_depth_max 128

  # A fork sees its parent only up to the fork entry. Parent writes after that
  # entry (but before the fork was created) are not part of the fork's history,
  # so the lookup seq is clamped to the fork entry's seq.
  defp resolve_ancestor_conversation_at_seq(conversation_id, at_seq) do
    resolve_ancestor_conversation_at_seq(conversation_id, at_seq, @ancestry_depth_max, MapSet.new())
  end

  defp resolve_ancestor_conversation_at_seq(conversation_id, at_seq, 0, _visited),
    do: {conversation_id, at_seq}

  defp resolve_ancestor_conversation_at_seq(conversation_id, at_seq, depth_remaining, visited) do
    if MapSet.member?(visited, conversation_id) do
      {conversation_id, at_seq}
    else
      case Repo.get(Conversation, conversation_id) do
        nil ->
          {conversation_id, at_seq}

        %Conversation{created_seq: created_seq, parent_conversation_id: parent_id} = conv
        when not is_nil(parent_id) and at_seq < created_seq ->
          resolve_ancestor_conversation_at_seq(
            parent_id,
            min(at_seq, fork_entry_seq(conv, at_seq)),
            depth_remaining - 1,
            MapSet.put(visited, conversation_id)
          )

        _ ->
          {conversation_id, at_seq}
      end
    end
  end

  defp fork_entry_seq(%Conversation{parent_entry_id: nil}, at_seq), do: at_seq

  defp fork_entry_seq(%Conversation{parent_entry_id: entry_id}, at_seq) do
    case Repo.get(SuperPi.Durable.Schemas.Entry, entry_id) do
      nil -> at_seq
      entry -> entry.seq
    end
  end

  defp find_active_doc(scope_kind, scope_id, kind, key) do
    Repo.one(
      from(d in Document,
        where:
          d.scope_kind == ^scope_kind and
            d.scope_id == ^scope_id and
            d.kind == ^kind and
            d.key == ^key and
            is_nil(d.retired_seq),
        order_by: [desc: d.id],
        limit: 1
      )
    )
  end

  defp reconstruct_doc_value(document_id, max_seq) do
    base_query =
      from(r in DocumentRevision,
        where: r.document_id == ^document_id and r.is_checkpoint_base == true,
        order_by: [desc: r.seq, desc: r.id],
        limit: 1
      )

    base_query =
      if is_integer(max_seq),
        do: from(r in base_query, where: r.seq <= ^max_seq),
        else: base_query

    case Repo.one(base_query) do
      %DocumentRevision{} = base_rev ->
        deltas_query =
          from(r in DocumentRevision,
            where:
              r.document_id == ^document_id and
                (r.seq > ^base_rev.seq or (r.seq == ^base_rev.seq and r.id > ^base_rev.id)),
            order_by: [asc: r.seq, asc: r.id]
          )

        deltas_query =
          if is_integer(max_seq),
            do: from(r in deltas_query, where: r.seq <= ^max_seq),
            else: deltas_query

        delta_revs = Repo.all(deltas_query)

        final_val =
          Enum.reduce(delta_revs, base_rev.value || %{}, fn rev, acc ->
            apply_ops(acc, Map.get(rev.ops, "ops", []))
          end)

        {final_val, length(delta_revs)}

      nil ->
        # Fallback if a legacy document has revisions without a checkpoint base marker.
        revs_query =
          from(r in DocumentRevision,
            where: r.document_id == ^document_id,
            order_by: [asc: r.seq, asc: r.id]
          )

        revs_query =
          if is_integer(max_seq),
            do: from(r in revs_query, where: r.seq <= ^max_seq),
            else: revs_query

        case Repo.all(revs_query) do
          [] ->
            {nil, 0}

          [first | delta_revs] ->
            final_val =
              Enum.reduce(delta_revs, first.value || %{}, fn rev, acc ->
                apply_ops(acc, Map.get(rev.ops, "ops", []))
              end)

            {final_val, length(delta_revs)}
        end
    end
  end

  defp compute_ops(old_map, new_map) do
    old_map
    |> Jsonpatch.diff(new_map)
    |> Enum.map(fn op -> Map.new(op, fn {k, v} -> {to_string(k), v} end) end)
  end

  defp apply_ops(base_map, []), do: base_map

  defp apply_ops(base_map, ops_maps) do
    case Jsonpatch.apply_patch(ops_maps, base_map) do
      {:ok, patched} ->
        patched

      {:error, reason} ->
        raise "Failed to apply JSON patch ops: #{inspect(reason)}"
    end
  end
end
