defmodule SuperPi.Durable.Invariants do
  @moduledoc """
  Read-only checks of the durable state (`R16`, `R17`, `T20`).

  `check/1` runs SQL queries against the active repo (SQLite or PostgreSQL) and returns a list of
  violations. It repairs nothing. Tests call it through `SuperPi.Testing.Invariants`. In
  production `SuperPi.Workers.InvariantWorker` runs it on a schedule (see its moduledoc).

  A violation is a map with the keys `:kind`, `:conversation_id`, `:task_id` and `:message`.
  An id that does not apply is `nil`. The check groups, and the kinds each can return:

  | Group | Kinds | What it finds |
  |---|---|---|
  | `:tool_calls` | `:tool_call_without_result`, `:tool_call_multiple_results` | A tool call of an assistant entry needs exactly one result entry after it, before the next entry that reuses the call id. |
  | `:leases` | `:terminal_task_leased` | A task in a terminal status holds a live lease. |
  | `:seqs` | `:duplicate_seq`, `:seq_out_of_order`, `:seq_beyond_counter`, `:document_seq_order` | A repeated seq, and the seq cases that no unique index covers. |
  | `:conversations` | `:missing_conversation` | An entry, task or submission whose conversation does not exist. |
  | `:links` | `:broken_task_link`, `:broken_conversation_link` | Dangling or inconsistent parent and child links of tasks and conversations. |
  | `:submissions` | `:submission_without_task` | A submission that left `queued` and has no task. |

  ## Tool calls that have no result

  The machine stores a result for every call of a finished turn. A turn that a crash interrupted
  has none, and `SuperPi.Durable.Context.derive/2` adds a synthetic result when it builds the
  provider history (`details.repaired`). That repair is not stored. So a missing result is legal
  in two cases, and the check skips them:

    * the conversation has a live task, and the call is in the newest assistant entry that has
      calls (the tools of the running turn have not all finished);
    * a task of the conversation was resumed (`attempt` above 0), so a crash can have
      interrupted a turn.

  Any other call without a result is a violation.

  ## Seq checks

  The unique indexes cover `(conversation_id, seq)` of entries and `(document_id, seq)` of
  revisions. The check repeats them (an index can be missing after a manual repair) and adds:

    * `:seq_out_of_order`: inside one conversation the seq of an entry must grow with its id,
      because the global seq row serializes writers.
    * `:seq_beyond_counter`: a stored seq above the global counter. The next `next_seq!/0` would
      reuse it.
    * `:document_seq_order`: a revision older than its document, or a document retired before it
      was created.

  ## Live owner

  `owner_node` stays on a finished task as history, so only the lease marks a live owner. A
  terminal status clears the lease (`SuperPi.Durable.Schemas.Task`). A lease that has run out on
  a terminal row (written before that change) is not a violation.

  ## Cost

  Each group scans its tables once. The tool call check loads one small tuple per call and per
  result, so it grows with the history. SQLite needs the JSON1 functions and window functions
  (version 3.25 or later).
  """

  import Ecto.Query

  alias SuperPi.Durable.Schemas.{
    Conversation,
    Document,
    DocumentRevision,
    Entry,
    Submission
  }

  alias SuperPi.Durable.Schemas.Task, as: TaskSchema
  alias SuperPi.Repo

  @type kind ::
          :tool_call_without_result
          | :tool_call_multiple_results
          | :terminal_task_leased
          | :duplicate_seq
          | :seq_out_of_order
          | :seq_beyond_counter
          | :document_seq_order
          | :missing_conversation
          | :broken_task_link
          | :broken_conversation_link
          | :submission_without_task

  @type violation :: %{
          kind: kind(),
          conversation_id: integer() | nil,
          task_id: integer() | nil,
          message: String.t()
        }

  @type group :: :tool_calls | :leases | :seqs | :conversations | :links | :submissions

  @groups [:tool_calls, :leases, :seqs, :conversations, :links, :submissions]

  # Rows listed per finding that can match many rows.
  @row_limit 50

  @doc "The check groups, in the order `check/1` runs them."
  @spec groups() :: [group()]
  def groups, do: @groups

  @doc """
  Runs the checks and returns every violation, or `[]` for a sound state.

  Options: `:only` and `:except` take lists of groups (see `groups/0`).
  """
  @spec check(keyword()) :: [violation()]
  def check(opts \\ []) do
    only = Keyword.get(opts, :only, groups())
    except = Keyword.get(opts, :except, [])

    for group <- @groups, group in only, group not in except, violation <- run(group) do
      violation
    end
  end

  defp run(:tool_calls), do: tool_calls()
  defp run(:leases), do: leases()
  defp run(:seqs), do: seqs()
  defp run(:conversations), do: conversations()
  defp run(:links), do: links()
  defp run(:submissions), do: submissions()

  @doc "Formats violations as one line each, for an error message or a log."
  @spec format([violation()]) :: String.t()
  def format(violations) do
    Enum.map_join(violations, "\n", fn v ->
      "  #{v.kind} (conversation #{inspect(v.conversation_id)}, task #{inspect(v.task_id)}): #{v.message}"
    end)
  end

  defp violation(kind, conversation_id, task_id, message),
    do: %{kind: kind, conversation_id: conversation_id, task_id: task_id, message: message}

  defp postgres?, do: Repo.active_repo() == SuperPi.Repo.Postgres

  defp terminal_statuses, do: TaskSchema.terminal_statuses()

  defp live_statuses, do: ~w(pending running waiting sleeping completing)

  # --- Tool calls ------------------------------------------------------------------------------

  @spec tool_calls() :: [violation()]
  defp tool_calls do
    calls = call_rows()

    if calls == [] do
      []
    else
      results = result_rows() |> Enum.group_by(fn {c, _e, id} -> {c, id} end, &elem(&1, 1))
      live = conversation_ids(from(t in TaskSchema, where: t.status in ^live_statuses()))
      resumed = conversation_ids(from(t in TaskSchema, where: t.attempt > 0))

      newest =
        Enum.reduce(calls, %{}, fn {c, e, _id}, acc -> Map.update(acc, c, e, &max(&1, e)) end)

      context = %{live: live, resumed: resumed, newest: newest}

      calls
      |> Enum.group_by(fn {c, _e, id} -> {c, id} end, &elem(&1, 1))
      |> Enum.flat_map(fn {{conv, id}, entries} ->
        call_violations(
          conv,
          id,
          Enum.sort(entries),
          Enum.sort(Map.get(results, {conv, id}, [])),
          context
        )
      end)
      |> Enum.sort_by(&{&1.conversation_id, &1.message})
    end
  end

  # A call id can repeat in one conversation (a fake model that always answers `call_1`). Each call
  # owns the results between its entry and the entry of the next call with the same id.
  defp call_violations(conv, id, entries, results, context) do
    entries
    |> Enum.zip(Enum.drop(entries, 1) ++ [nil])
    |> Enum.flat_map(fn {entry, next} ->
      count = Enum.count(results, &(&1 > entry and (is_nil(next) or &1 < next)))

      cond do
        count == 1 ->
          []

        count > 1 ->
          [
            violation(
              :tool_call_multiple_results,
              conv,
              nil,
              "tool call #{inspect(id)} of entry #{entry} has #{count} results"
            )
          ]

        excused?(conv, entry, context) ->
          []

        true ->
          [
            violation(
              :tool_call_without_result,
              conv,
              nil,
              "tool call #{inspect(id)} of entry #{entry} has no result"
            )
          ]
      end
    end)
  end

  defp excused?(conv, entry, %{live: live, resumed: resumed, newest: newest}) do
    MapSet.member?(resumed, conv) or
      (MapSet.member?(live, conv) and Map.get(newest, conv) == entry)
  end

  defp conversation_ids(query) do
    query |> select([t], t.conversation_id) |> distinct(true) |> Repo.all() |> MapSet.new()
  end

  # `{conversation_id, entry_id, call_id}` of every tool call block of an assistant message.
  defp call_rows do
    sql =
      if postgres?() do
        """
        SELECT e.conversation_id, e.id, COALESCE(c->>'id', 'unknown')
        FROM entries e
        CROSS JOIN LATERAL jsonb_array_elements(
          CASE WHEN jsonb_typeof(e.data->'content') = 'array' THEN e.data->'content' ELSE '[]'::jsonb END
        ) AS c
        WHERE e.kind = 'pi.message' AND e.data->>'role' = 'assistant' AND c->>'type' = 'tool_call'
        ORDER BY e.conversation_id, e.id
        """
      else
        """
        SELECT e.conversation_id, e.id, COALESCE(json_extract(j.value, '$.id'), 'unknown')
        FROM entries e, json_each(e.data, '$.content') j
        WHERE e.kind = 'pi.message' AND json_extract(e.data, '$.role') = 'assistant'
          AND CASE WHEN j.type = 'object' THEN json_extract(j.value, '$.type') END = 'tool_call'
        ORDER BY e.conversation_id, e.id
        """
      end

    Repo.query!(sql).rows |> Enum.map(fn [c, e, id] -> {c, e, to_string(id)} end)
  end

  # `{conversation_id, entry_id, tool_call_id}` of every tool result message.
  defp result_rows do
    sql =
      if postgres?() do
        """
        SELECT conversation_id, id, COALESCE(data->>'tool_call_id', 'unknown')
        FROM entries WHERE kind = 'pi.message' AND data->>'role' = 'tool'
        """
      else
        """
        SELECT conversation_id, id, COALESCE(json_extract(data, '$.tool_call_id'), 'unknown')
        FROM entries WHERE kind = 'pi.message' AND json_extract(data, '$.role') = 'tool'
        """
      end

    Repo.query!(sql).rows |> Enum.map(fn [c, e, id] -> {c, e, to_string(id)} end)
  end

  # --- Leases ----------------------------------------------------------------------------------

  @spec leases() :: [violation()]
  defp leases do
    now_ms = Repo.db_now_ms()

    from(t in TaskSchema,
      where:
        t.status in ^terminal_statuses() and not is_nil(t.lease) and
          (is_nil(t.lease_expires_ms) or t.lease_expires_ms > ^now_ms),
      order_by: t.id,
      limit: @row_limit,
      select: {t.id, t.conversation_id, t.status, t.lease_expires_ms}
    )
    |> Repo.all()
    |> Enum.map(fn {id, conv, status, expires} ->
      violation(
        :terminal_task_leased,
        conv,
        id,
        "task #{id} is #{status} and still holds a lease (expires at #{inspect(expires)} ms)"
      )
    end)
  end

  # --- Seqs ------------------------------------------------------------------------------------

  @spec seqs() :: [violation()]
  defp seqs do
    duplicate_entry_seqs() ++
      duplicate_revision_seqs() ++
      entry_seq_order() ++ seqs_beyond_counter() ++ document_seq_order()
  end

  defp duplicate_entry_seqs do
    from(e in Entry,
      group_by: [e.conversation_id, e.seq],
      having: count(e.id) > 1,
      order_by: [e.conversation_id, e.seq],
      limit: @row_limit,
      select: {e.conversation_id, e.seq, count(e.id)}
    )
    |> Repo.all()
    |> Enum.map(fn {conv, seq, count} ->
      violation(:duplicate_seq, conv, nil, "#{count} entries share seq #{seq}")
    end)
  end

  defp duplicate_revision_seqs do
    from(r in DocumentRevision,
      join: d in Document,
      on: d.id == r.document_id,
      group_by: [r.document_id, r.seq, d.scope_kind, d.scope_id],
      having: count(r.id) > 1,
      order_by: [r.document_id, r.seq],
      limit: @row_limit,
      select: {r.document_id, r.seq, d.scope_kind, d.scope_id, count(r.id)}
    )
    |> Repo.all()
    |> Enum.map(fn {doc, seq, scope_kind, scope_id, count} ->
      violation(
        :duplicate_seq,
        scope_conversation(scope_kind, scope_id),
        nil,
        "#{count} revisions of document #{doc} share seq #{seq}"
      )
    end)
  end

  defp entry_seq_order do
    sql = """
    SELECT conversation_id, id, seq, prev_seq FROM (
      SELECT conversation_id, id, seq,
             LAG(seq) OVER (PARTITION BY conversation_id ORDER BY id) AS prev_seq
      FROM entries
    ) ordered
    WHERE prev_seq IS NOT NULL AND seq < prev_seq
    ORDER BY conversation_id, id
    LIMIT #{@row_limit}
    """

    Repo.query!(sql).rows
    |> Enum.map(fn [conv, id, seq, prev] ->
      violation(
        :seq_out_of_order,
        conv,
        nil,
        "entry #{id} has seq #{seq}, below the seq #{prev} of the entry before it"
      )
    end)
  end

  # `{schema, column}` of every stored seq. Every one must be at most the global counter.
  @seq_columns [
    {Entry, :seq},
    {TaskSchema, :created_seq},
    {TaskSchema, :updated_seq},
    {Conversation, :created_seq},
    {Submission, :created_seq},
    {Submission, :updated_seq},
    {Document, :created_seq},
    {Document, :retired_seq},
    {DocumentRevision, :seq}
  ]

  # The check is not one snapshot, and a writer may commit while it runs: a seq and a counter that
  # it allocated after the first read. The counter only grows, so a row is above it only when it
  # is above the counter read after the row. The first read narrows the rows to look at.
  defp seqs_beyond_counter do
    with first when is_integer(first) <- counter() do
      candidates = Enum.flat_map(@seq_columns, &beyond(&1, first))

      case counter() do
        last when is_integer(last) ->
          for {schema, column, id, value} <- candidates, value > last do
            table = schema.__schema__(:source)

            violation(
              :seq_beyond_counter,
              row_conversation(schema, id),
              if(schema == TaskSchema, do: id),
              "#{table} #{id} has #{column} #{value}, above the global counter #{last}"
            )
          end

        _ ->
          []
      end
    else
      _ -> []
    end
  end

  defp counter do
    case Repo.query!("SELECT seq FROM record_ids WHERE name = 'global_seq'").rows do
      [[counter]] -> counter
      _ -> nil
    end
  end

  defp beyond({schema, column}, counter) do
    from(r in schema,
      where: field(r, ^column) > ^counter,
      order_by: r.id,
      limit: @row_limit,
      select: {r.id, field(r, ^column)}
    )
    |> Repo.all()
    |> Enum.map(fn {id, value} -> {schema, column, id, value} end)
  end

  defp document_seq_order do
    before_document =
      from(r in DocumentRevision,
        join: d in Document,
        on: d.id == r.document_id,
        where: r.seq < d.created_seq,
        order_by: r.id,
        limit: @row_limit,
        select: {r.document_id, r.seq, d.created_seq, d.scope_kind, d.scope_id}
      )
      |> Repo.all()
      |> Enum.map(fn {doc, seq, created, scope_kind, scope_id} ->
        violation(
          :document_seq_order,
          scope_conversation(scope_kind, scope_id),
          nil,
          "a revision of document #{doc} has seq #{seq}, below the document seq #{created}"
        )
      end)

    retired_early =
      from(d in Document,
        where: not is_nil(d.retired_seq) and d.retired_seq < d.created_seq,
        order_by: d.id,
        limit: @row_limit,
        select: {d.id, d.created_seq, d.retired_seq, d.scope_kind, d.scope_id}
      )
      |> Repo.all()
      |> Enum.map(fn {doc, created, retired, scope_kind, scope_id} ->
        violation(
          :document_seq_order,
          scope_conversation(scope_kind, scope_id),
          nil,
          "document #{doc} was retired at seq #{retired}, before its creation at seq #{created}"
        )
      end)

    before_document ++ retired_early
  end

  defp scope_conversation("conversation", id), do: id
  defp scope_conversation(_kind, _id), do: nil

  defp row_conversation(Conversation, id), do: id

  defp row_conversation(schema, id) when schema in [Entry, TaskSchema, Submission],
    do: Repo.one(from(r in schema, where: r.id == ^id, select: r.conversation_id))

  defp row_conversation(_schema, _id), do: nil

  # --- Conversations ---------------------------------------------------------------------------

  @spec conversations() :: [violation()]
  defp conversations do
    orphans(Entry, "entry") ++ orphans(TaskSchema, "task") ++ orphans(Submission, "submission")
  end

  defp orphans(schema, label) do
    from(r in schema,
      left_join: c in Conversation,
      on: c.id == r.conversation_id,
      where: is_nil(c.id),
      order_by: r.id,
      limit: @row_limit,
      select: {r.id, r.conversation_id}
    )
    |> Repo.all()
    |> Enum.map(fn {id, conv} ->
      violation(
        :missing_conversation,
        conv,
        if(schema == TaskSchema, do: id),
        "#{label} #{id} belongs to conversation #{conv}, which does not exist"
      )
    end)
  end

  # --- Task tree and fork links ----------------------------------------------------------------

  @spec links() :: [violation()]
  defp links do
    dangling_task_owners() ++
      terminal_owner_with_live_child() ++
      dangling_waiting_on() ++
      task_cycles() ++
      conversation_owner_links() ++
      conversation_parent_links() ++ conversation_cycles()
  end

  defp dangling_task_owners do
    from(t in TaskSchema,
      left_join: o in TaskSchema,
      on: o.id == t.owner_task_id,
      where: not is_nil(t.owner_task_id) and is_nil(o.id),
      order_by: t.id,
      limit: @row_limit,
      select: {t.id, t.conversation_id, t.owner_task_id}
    )
    |> Repo.all()
    |> Enum.map(fn {id, conv, owner} ->
      violation(
        :broken_task_link,
        conv,
        id,
        "task #{id} is owned by task #{owner}, which does not exist"
      )
    end)
  end

  # `complete_task/2` waits for the live children (`completing`) and `cancel_task/2` aborts them,
  # so a settled owner cannot have a live foreground child.
  defp terminal_owner_with_live_child do
    from(c in TaskSchema,
      join: o in TaskSchema,
      on: o.id == c.owner_task_id,
      where:
        o.status in ^terminal_statuses() and c.status not in ^terminal_statuses() and
          c.background == false,
      order_by: c.id,
      limit: @row_limit,
      select: {c.id, c.conversation_id, c.status, o.id, o.status}
    )
    |> Repo.all()
    |> Enum.map(fn {id, conv, status, owner, owner_status} ->
      violation(
        :broken_task_link,
        conv,
        id,
        "task #{id} is #{status} but its owner task #{owner} is #{owner_status}"
      )
    end)
  end

  defp dangling_waiting_on do
    waiting =
      from(t in TaskSchema,
        where: t.status == "waiting",
        select: {t.id, t.conversation_id, t.waiting_on_task_ids}
      )
      |> Repo.all()

    ids =
      waiting
      |> Enum.flat_map(fn {_id, _conv, waiting_on} -> waiting_ids(waiting_on) end)
      |> Enum.uniq()

    existing =
      if ids == [],
        do: MapSet.new(),
        else: from(t in TaskSchema, where: t.id in ^ids, select: t.id) |> Repo.all() |> MapSet.new()

    for {id, conv, waiting_on} <- waiting,
        missing <- waiting_ids(waiting_on),
        not MapSet.member?(existing, missing) do
      violation(
        :broken_task_link,
        conv,
        id,
        "task #{id} waits on task #{missing}, which does not exist"
      )
    end
  end

  defp waiting_ids(%{"ids" => ids}) when is_list(ids), do: Enum.filter(ids, &is_integer/1)
  defp waiting_ids(_other), do: []

  defp task_cycles do
    parents =
      from(t in TaskSchema,
        where: not is_nil(t.owner_task_id),
        select: {t.id, t.owner_task_id, t.conversation_id}
      )
      |> Repo.all()

    members = parents |> Map.new(fn {id, owner, _conv} -> {id, owner} end) |> cycle_members()

    for {id, _owner, conv} <- parents, id in members do
      violation(:broken_task_link, conv, id, "task #{id} is its own ancestor in the task tree")
    end
  end

  defp conversation_owner_links do
    dangling =
      from(c in Conversation,
        left_join: o in TaskSchema,
        on: o.id == c.owner_task_id,
        where: not is_nil(c.owner_task_id) and is_nil(o.id),
        order_by: c.id,
        limit: @row_limit,
        select: {c.id, c.owner_task_id}
      )
      |> Repo.all()
      |> Enum.map(fn {id, owner} ->
        violation(
          :broken_conversation_link,
          id,
          nil,
          "conversation #{id} is owned by task #{owner}, which does not exist"
        )
      end)

    mismatched =
      from(c in Conversation,
        where:
          (c.owner_kind == "task" and is_nil(c.owner_task_id)) or
            (c.owner_kind != "task" and not is_nil(c.owner_task_id)),
        order_by: c.id,
        limit: @row_limit,
        select: {c.id, c.owner_kind, c.owner_task_id}
      )
      |> Repo.all()
      |> Enum.map(fn {id, kind, owner} ->
        violation(
          :broken_conversation_link,
          id,
          nil,
          "conversation #{id} has owner_kind #{inspect(kind)} and owner_task_id #{inspect(owner)}"
        )
      end)

    dangling ++ mismatched
  end

  defp conversation_parent_links do
    dangling =
      from(c in Conversation,
        left_join: p in Conversation,
        on: p.id == c.parent_conversation_id,
        where: not is_nil(c.parent_conversation_id) and is_nil(p.id),
        order_by: c.id,
        limit: @row_limit,
        select: {c.id, c.parent_conversation_id}
      )
      |> Repo.all()
      |> Enum.map(fn {id, parent} ->
        violation(
          :broken_conversation_link,
          id,
          nil,
          "conversation #{id} forks conversation #{parent}, which does not exist"
        )
      end)

    # The fork entry must exist and belong to the parent. `Context` reads the parent's entries up
    # to it.
    bad_entry =
      from(c in Conversation,
        left_join: e in Entry,
        on: e.id == c.parent_entry_id,
        where:
          not is_nil(c.parent_entry_id) and
            (is_nil(e.id) or is_nil(c.parent_conversation_id) or
               e.conversation_id != c.parent_conversation_id),
        order_by: c.id,
        limit: @row_limit,
        select: {c.id, c.parent_entry_id, c.parent_conversation_id}
      )
      |> Repo.all()
      |> Enum.map(fn {id, entry, parent} ->
        violation(
          :broken_conversation_link,
          id,
          nil,
          "conversation #{id} forks at entry #{entry}, which is not an entry of its parent #{inspect(parent)}"
        )
      end)

    dangling ++ bad_entry
  end

  # `Context.visible_entries_with_graph/1` follows the parents without a visited set. A loop would
  # never end.
  defp conversation_cycles do
    parents =
      from(c in Conversation,
        where: not is_nil(c.parent_conversation_id),
        select: {c.id, c.parent_conversation_id}
      )
      |> Repo.all()
      |> Map.new()

    for id <- cycle_members(parents) do
      violation(
        :broken_conversation_link,
        id,
        nil,
        "conversation #{id} is its own ancestor in the fork tree"
      )
    end
  end

  # The ids of `parents` (`%{id => parent_id}`) that reach themselves.
  defp cycle_members(parents) do
    limit = map_size(parents)
    Enum.filter(Map.keys(parents), &reaches?(parents, Map.get(parents, &1), &1, limit))
  end

  defp reaches?(_parents, nil, _target, _steps), do: false
  defp reaches?(_parents, _current, _target, 0), do: false
  defp reaches?(_parents, target, target, _steps), do: true

  defp reaches?(parents, current, target, steps),
    do: reaches?(parents, Map.get(parents, current), target, steps - 1)

  # --- Submissions -----------------------------------------------------------------------------

  @spec submissions() :: [violation()]
  defp submissions do
    sql =
      if postgres?() do
        """
        SELECT s.id, s.conversation_id, s.status, s.payload->>'task_id'
        FROM submissions s
        LEFT JOIN tasks t
          ON t.conversation_id = s.conversation_id
         AND t.id = CASE WHEN jsonb_typeof(s.payload->'task_id') = 'number'
                         THEN (s.payload->>'task_id')::bigint END
        WHERE s.status <> 'queued' AND t.id IS NULL
        ORDER BY s.id
        LIMIT #{@row_limit}
        """
      else
        """
        SELECT s.id, s.conversation_id, s.status, json_extract(s.payload, '$.task_id')
        FROM submissions s
        LEFT JOIN tasks t
          ON t.conversation_id = s.conversation_id
         AND t.id = json_extract(s.payload, '$.task_id')
        WHERE s.status <> 'queued' AND t.id IS NULL
        ORDER BY s.id
        LIMIT #{@row_limit}
        """
      end

    Repo.query!(sql).rows
    |> Enum.map(fn [id, conv, status, task_id] ->
      violation(
        :submission_without_task,
        conv,
        nil,
        "submission #{id} is #{status} and its task #{inspect(task_id)} does not exist in the conversation"
      )
    end)
  end
end
