defmodule SuperPi.Durable.FaultSweepTest do
  @moduledoc """
  A fault at any storage write of a turn leaves the same result as a clean run, or a clean
  failure (`SuperPi.Testing.FaultPoint`, R17, T22).

  For each turn shape (text only, one tool, parallel tools, a subagent, compaction) a run happens
  once clean. Its write statements are the write points N (the smaller count of two clean runs,
  because a few trailing writes race with the end of the run). Then one run per point, with one
  of these faults at that write:

    * `:process` - the conversation machine that ran the write is killed. The local supervisor
      restarts it and the new machine resumes the turn.
    * a database error that the driver raises (`:sqlite_error` on SQLite, `:serialization_failure`
      and `:deadlock` on PostgreSQL). The machine fails its write and recovers, or stops.

  The full sweep (every point, tag `:sweep`, `make test-sweep`) and a sample of three points per
  shape and fault (first, middle, last, in the default suite) check the same things.

  ## Equivalence

  A run is accepted when it ends in one of two ways:

    1. The same result as the clean run: the turn task has the same final status, the stored
       transcript has the same messages (tool results excluded, see below), and compaction
       entries are as many.
    2. A clean failure: the caller got an error or an exit, the turn task is `failed`, `aborted`
       or was never placed, and the stored transcript is a prefix of the clean one. The fault
       happened before the turn could finish, and nothing was invented or repeated.

  Both need all of these:

    * the run settled (the turn task is terminal and every machine is idle), no run hangs
    * at least one fault fired (`fired >= 1`), so a run cannot pass without a fault
    * `SuperPi.Testing.Invariants` hold (`SuperPi.Durable.Invariants.check/0`)
    * the event grammar holds (`SuperPi.Testing.Events.check_grammar/2`) except a second
      `turn_started` of a resumed turn (known, see the tests tagged `:known_bug`)
    * a tool applied at most once per key (`ledger_apply`) and never more often than in the
      clean run

  Tool results are left out of the transcript comparison. A kill after the tool call entry and
  before its result leaves no stored result. The next request adds a synthetic "interrupted"
  result (`SuperPi.Durable.Context.repair_tool_pairs/1`, R11), so the model sees one. The call may
  then never run: at most once, not exactly once.

  ## Known differences

  A difference that is not accepted is a defect that this card reports and does not fix. Each is a
  test with `@tag :known_bug` that names the turn shape and the write index (counted on SQLite,
  the default backend) and asserts the wish. Until it is fixed the sweep tolerates the difference
  by reason, in `@known`. A fix removes the entry from `@known` and the tag from its test.
  `FAULT_SWEEP_REPORT=1 make test-sweep` prints each point that is not the clean result, to find
  the index of a difference.

  ## How a run goes

  Each run has its own sandbox (`Ecto.Adapters.SQL.Sandbox`), so one run cannot touch another.
  Machines run under the local supervisor with `restart: :transient`. Only processes other than
  the test process count as writers. A fault can hit any writer, the machines, the Oban job of a
  subagent (a test drains the queue from its own process), and the flusher.

  The run uses the fake LLM through `llm_responder`, `SuperPi.Testing.LedgerTool`, and waits with
  `SuperPi.Testing.Wait`. It does not use the virtual clock: no shape here sleeps, retries or
  arms a timer, and a machine that the supervisor restarts could not reach the clock of the test.
  """
  use ExUnit.Case, async: false

  import Ecto.Query

  alias SuperPi.Conversation.{Locator, Machine}
  alias SuperPi.Durable.Invariants
  alias SuperPi.Durable.Schemas.{Entry, Task}
  alias SuperPi.Durable.Storage
  alias SuperPi.Plugins.Subagent
  alias SuperPi.Repo
  alias SuperPi.TestSupport.Faults
  alias SuperPi.Testing.{Events, FaultPoint, LedgerTool, Sandbox, Wait}

  @shapes [:text, :tool, :parallel, :subagent, :compaction]
  @faults [:process | FaultPoint.db_faults()]

  # {shape or :any, fault kind (:process, :db or :any), reason}. Each has a `:known_bug` test below.
  @known [
    {:any, :any, :duplicate_assistant},
    {:subagent, :any, :missing_child_summary},
    {:subagent, :db, {:invariant, :tool_call_without_result}}
  ]

  # --- Shapes ---

  defp tool_loop(calls, final) do
    fn payload, _ctx ->
      if Enum.any?(payload.messages, &(&1["role"] == "tool")) do
        {:ok, Faults.text_msg(final)}
      else
        {:ok, %{"role" => "assistant", "content" => calls}}
      end
    end
  end

  defp call(id, key),
    do: %{
      "type" => "tool_call",
      "id" => id,
      "name" => "ledger_apply",
      "arguments" => %{"key" => key}
    }

  defp shape(:text),
    do: %{responder: fn _p, _c -> {:ok, Faults.text_msg("hello")} end, op: :submit}

  defp shape(:tool),
    do: %{responder: tool_loop([call("c1", "k1")], "done"), ledger: true, op: :submit}

  defp shape(:parallel) do
    %{
      responder: tool_loop([call("c1", "k1"), call("c2", "k2")], "done"),
      ledger: true,
      op: :submit
    }
  end

  defp shape(:subagent) do
    parent = fn payload, _ctx ->
      if Enum.any?(payload.messages, &(&1["role"] == "tool")) do
        {:ok, Faults.text_msg("all done")}
      else
        args = %{"role" => "scout", "prompt" => "where is the router?"}
        {:ok, Faults.tool_call_msg("d1", "delegate_subagent", args)}
      end
    end

    %{
      responder: parent,
      extensions: [{Subagent, []}],
      child: fn _p, _c -> {:ok, Faults.text_msg("lib/router.ex")} end,
      op: :submit,
      drain: true
    }
  end

  # Manual compaction of a history that has six question and answer pairs.
  defp shape(:compaction), do: %{responder: nil, op: :compact, seed: 6}

  # --- One run ---

  # Runs `shape_name` once in a fresh sandbox and returns what it left behind. `fault` is the
  # option list of `FaultPoint.start/1`.
  defp run(shape_name, fault) do
    isolated(fn ->
      shape = shape(shape_name)
      ledger = LedgerTool.new()
      conv = Storage.create_conversation!(agent: agent())
      seed_history(conv, shape[:seed])
      events = Events.capture(conv.id)

      if shape[:child],
        do: Application.put_env(:super_pi, :subagent_machine_opts, llm_responder: shape.child)

      extensions =
        Map.get(shape, :extensions, []) ++
          if(shape[:ledger], do: [LedgerTool.extension(ledger)], else: [])

      machine_opts =
        [extensions: extensions] ++
          if(shape.responder, do: [llm_responder: shape.responder], else: [])

      # The fault point counts from here, so the writes of the machine start (recovery) are write
      # points too. The machine settles before the turn starts: otherwise the count would depend on
      # how far the start got.
      fp = FaultPoint.start(fault)

      {:ok, _pid} =
        Locator.ensure_started(conv.id, machine_opts, restart: :transient, supervision: :local)

      await_started(fp)
      reply = drive(shape, conv)
      settled? = settle(conv, shape)

      result = %{
        reply: reply_kind(reply),
        settled?: settled?,
        fired: FaultPoint.fired(fp),
        writes: FaultPoint.writes(fp),
        status: turn_status(conv),
        transcript: transcript(conv),
        compactions: count_entries(conv, "pi.compaction"),
        ledger: %{"k1" => LedgerTool.count(ledger, "k1"), "k2" => LedgerTool.count(ledger, "k2")},
        grammar: Events.check_grammar(events, complete: false),
        invariants: Enum.map(Invariants.check(), &{&1.kind, &1.message})
      }

      FaultPoint.stop(fp)
      result
    end)
  end

  defp agent do
    %{"model" => "m", "executionMode" => "auto", "workspacePaths" => [File.cwd!()]}
  end

  defp seed_history(_conv, nil), do: :ok

  defp seed_history(conv, pairs) do
    for i <- 1..pairs do
      for {role, text} <- [{"user", "Question #{i} x"}, {"assistant", "Answer #{i} y"}] do
        Storage.append_entry!(conv.id, "pi.message", %{
          "role" => role,
          "content" => [%{"type" => "text", "text" => text <> String.duplicate(" pad", 40)}]
        })
      end
    end
  end

  # Starts the turn and returns what the caller got. A subagent turn needs the Oban queue
  # drained while it waits.
  defp drive(shape, conv) do
    case Locator.whereis(conv.id) do
      nil -> {:error, :no_machine}
      pid -> drive(shape, pid, conv)
    end
  end

  defp drive(%{op: :submit} = shape, pid, _conv) do
    caller = Elixir.Task.async(fn -> Machine.safe_submit(pid, "go", timeout: 20_000) end)

    try do
      Wait.eventually(
        fn ->
          case Elixir.Task.yield(caller, 0) do
            {:ok, reply} ->
              {:done, reply}

            nil ->
              drain(shape)
              false
          end
        end,
        timeout: 6_000,
        interval: 10
      )
      |> elem(1)
    rescue
      ExUnit.AssertionError ->
        Elixir.Task.shutdown(caller, :brutal_kill)
        {:error, :no_reply}
    end
  end

  defp drive(%{op: :compact}, pid, _conv) do
    Machine.compact(pid, keep_recent_tokens: 100, timeout: 20_000)
  catch
    :exit, reason -> {:exit, reason}
  end

  # The machine has recovered and idles, or a fault ended it and none runs.
  defp await_started(fp) do
    Wait.eventually(
      fn -> machines_idle?() and (Locator.all() != [] or FaultPoint.fired(fp) > 0) end,
      timeout: 3_000,
      interval: 10
    )

    :ok
  rescue
    ExUnit.AssertionError -> :ok
  end

  # The child of a delegation runs in an Oban job. The job runs in a process of its own, as a
  # writer like the machines. A fault can hit it too.
  defp drain(%{drain: true}) do
    job =
      Elixir.Task.async(fn ->
        try do
          Oban.drain_queue(queue: :subagents)
        rescue
          e -> {:drain_failed, e.__struct__}
        end
      end)

    Elixir.Task.yield(job, 1_500) || Elixir.Task.shutdown(job, :brutal_kill)
  end

  defp drain(_shape), do: :ok

  # The turn is over when its task is terminal (or was never placed) and every machine is idle.
  defp settle(conv, shape) do
    Wait.eventually(
      fn ->
        drain(shape)
        turn_over?(conv, shape) and machines_idle?()
      end,
      timeout: 4_000,
      interval: 10
    )

    true
  rescue
    ExUnit.AssertionError -> false
  end

  defp turn_over?(_conv, %{op: :compact}), do: true

  defp turn_over?(conv, _shape),
    do: turn_status(conv) in [nil, "completed", "failed", "aborted", "cancelled"]

  defp machines_idle? do
    Elixir.Task.Supervisor.children(SuperPi.ToolTaskSupervisor) == [] and
      Enum.all?(Locator.all(), fn {_id, pid} ->
        try do
          {state, _data} = :gen_statem.call(pid, :get_state, 500)
          state == :idle
        catch
          :exit, _ -> false
        end
      end)
  end

  # --- What a run leaves ---

  defp turn_status(conv) do
    Repo.one(
      from(t in Task,
        where: t.conversation_id == ^conv.id and t.kind == "pi.generation",
        order_by: [desc: t.id],
        limit: 1,
        select: t.status
      )
    )
  end

  defp count_entries(conv, kind) do
    Repo.one(
      from(e in Entry, where: e.conversation_id == ^conv.id and e.kind == ^kind, select: count())
    )
  end

  defp transcript(conv) do
    from(e in Entry,
      where: e.conversation_id == ^conv.id and e.kind == "pi.message",
      order_by: [asc: e.id]
    )
    |> Repo.all()
    |> Enum.map(fn %{data: data} ->
      case data["role"] do
        "tool" -> {"tool", data["tool_call_id"]}
        role -> {role, summary(data["content"])}
      end
    end)
  end

  defp summary(content) when is_list(content) do
    Enum.map(content, fn
      %{"type" => "text", "text" => text} -> String.slice(text, 0, 20)
      %{"type" => "tool_call", "id" => id} -> {:call, id}
      other -> other["type"]
    end)
  end

  defp summary(other), do: other

  defp reply_kind({:ok, _}), do: :ok
  defp reply_kind({:error, reason}), do: reason_kind(reason)
  defp reply_kind({:exit, reason}), do: {:exit, reason_kind(reason)}
  defp reply_kind(other), do: other

  defp reason_kind({:killed, _call}), do: :killed
  defp reason_kind({{:shutdown, {:recovery_failed, _}}, _call}), do: :recovery_failed
  defp reason_kind({{%{__exception__: true} = e, _stack}, _call}), do: {:crashed, e.__struct__}
  defp reason_kind({%{__exception__: true} = e, _stack}), do: {:crashed, e.__struct__}
  defp reason_kind({reason, _call}) when is_atom(reason), do: reason
  defp reason_kind(other), do: other

  # --- Equivalence ---

  # The transcript without tool results, see the moduledoc.
  defp plain(transcript), do: Enum.reject(transcript, &match?({"tool", _}, &1))

  # `:same`, `{:clean_failure, reply}` or `{:differs, reasons}`.
  defp classify(clean, run) do
    reasons =
      List.flatten([
        if(run.settled?, do: [], else: :stuck),
        if(run.fired >= 1, do: [], else: :no_fault_fired),
        for({kind, _message} <- run.invariants, do: {:invariant, kind}),
        grammar_reasons(run.grammar),
        ledger_reasons(clean, run)
      ])

    clean_t = plain(clean.transcript)
    run_t = plain(run.transcript)

    complete? =
      run.status == clean.status and run_t == clean_t and run.compactions == clean.compactions

    failed? = run.status in [nil, "failed", "aborted"] or run.compactions < clean.compactions

    cond do
      reasons != [] -> {:differs, reasons}
      complete? -> :same
      failed? and List.starts_with?(clean_t, run_t) -> {:clean_failure, run.reply}
      true -> {:differs, transcript_reasons(clean_t, run_t, run.status)}
    end
  end

  defp transcript_reasons(clean_t, run_t, status) do
    List.flatten([
      if(duplicate_assistant?(clean_t, run_t), do: :duplicate_assistant, else: []),
      if(missing_child_summary?(clean_t, run_t), do: :missing_child_summary, else: []),
      {:transcript, status}
    ])
    |> case do
      [_ | [_ | _]] = reasons -> Enum.reject(reasons, &match?({:transcript, _}, &1))
      reasons -> reasons
    end
  end

  # The same assistant message twice in a row, where the clean run has it once.
  defp duplicate_assistant?(clean_t, run_t) do
    run_t |> Enum.chunk_every(2, 1, :discard) |> Enum.any?(fn [a, b] -> a == b end) and
      not (clean_t |> Enum.chunk_every(2, 1, :discard) |> Enum.any?(fn [a, b] -> a == b end))
  end

  defp missing_child_summary?(clean_t, run_t),
    do: summary_messages(clean_t) != [] and summary_messages(run_t) == []

  defp summary_messages(transcript),
    do: Enum.filter(transcript, &match?({"user", ["Subagent" <> _]}, &1))

  # A resumed turn publishes `turn_started` again: known, one `:known_bug` test per shape.
  defp grammar_reasons(violations) do
    case Enum.reject(violations, &match?({:turn_duplicate_start, _}, &1)) do
      [] -> []
      rest -> [{:grammar, rest}]
    end
  end

  # A tool runs at most once per key, and not more often than in the clean run.
  defp ledger_reasons(clean, run) do
    for {key, count} <- run.ledger,
        count > Map.fetch!(clean.ledger, key),
        do: {:ledger, key, count}
  end

  defp tolerated?(shape, fault, reason) do
    kind = if fault == :process, do: :process, else: :db

    Enum.any?(@known, fn
      {s, k, ^reason} when s in [:any, shape] and k in [:any, kind] -> true
      _ -> false
    end)
  end

  # Returns `:ok`, or flunks with what differs. `at` is the write index of the run.
  defp assert_equivalent!(shape, fault, at, clean, run) do
    case classify(clean, run) do
      :same ->
        :ok

      {:clean_failure, _reply} ->
        :ok

      {:differs, reasons} ->
        case Enum.reject(reasons, &tolerated?(shape, fault, &1)) do
          [] ->
            :ok

          unknown ->
            flunk(
              "#{shape} with #{fault} at write #{at} differs from the clean run: " <>
                "#{inspect(unknown)}\nrun: #{inspect(run, limit: :infinity)}\n" <>
                "clean: #{inspect(clean, limit: :infinity)}"
            )
        end
    end
  end

  # Three clean runs. A few writes depend on how the processes interleave (parallel tools, the
  # child of a subagent), so the sure points are the smallest count. A database fault is armed
  # by any writer, so for it every writer counts, not only the machines.
  defp clean_run(shape, fault) do
    count = if fault == :process, do: [], else: [kill: :any]
    runs = for _ <- 1..3, do: run(shape, count)

    assert Enum.all?(runs, & &1.settled?), "the clean run of #{shape} did not settle"

    # Two of three runs agree on the transcript. One odd run under load is not a verdict.
    [first | _] =
      agreeing =
      runs
      |> Enum.group_by(&plain(&1.transcript))
      |> Map.values()
      |> Enum.max_by(&length/1)

    assert length(agreeing) >= 2, "the clean run of #{shape} is not deterministic"
    assert first.invariants == [] and first.grammar == [] and first.fired == 0

    %{first | writes: runs |> Enum.map(& &1.writes) |> Enum.min()}
  end

  defp sweep(shape, fault, points_fun) do
    clean = clean_run(shape, fault)
    assert clean.writes > 0, "no write point in the clean run of #{shape}"

    Enum.reduce(points_fun.(clean.writes), clean.writes, fn at, floor ->
      {_outcome, floor} = run_point(shape, fault, at, floor, clean)
      floor
    end)
  end

  # A point at or below `floor`, the smallest write count that any run showed, always fires. A
  # point above it fires only when the run happens to have that write, so it gets three tries
  # and is skipped when it never does. A run that ends without a fault lowers the floor.
  defp run_point(shape, fault, at, floor, clean, tries \\ 3) do
    result = run(shape, at: at, fault: fault)
    floor = if result.fired == 0, do: min(floor, result.writes), else: floor

    cond do
      result.fired >= 1 ->
        report(shape, fault, at, clean, result)
        assert_equivalent!(shape, fault, at, clean, result)
        {:ok, floor}

      at > floor and tries > 1 ->
        run_point(shape, fault, at, floor, clean, tries - 1)

      at > floor ->
        {:skipped, floor}

      true ->
        flunk("#{shape} with #{fault} at write #{at}: no fault fired, the run is vacuous")
    end
  end

  # `FAULT_SWEEP_REPORT=1 make test-sweep` prints every point that is not the clean result, with
  # its reasons. Use it to find the write index of a difference for `@defects`.
  defp report(shape, fault, at, clean, run) do
    if System.get_env("FAULT_SWEEP_REPORT") do
      case classify(clean, run) do
        :same when run.grammar == [] ->
          :ok

        :same ->
          IO.puts("POINT #{shape} #{fault} #{at} same, turn_started twice")

        {:clean_failure, _} ->
          IO.puts("POINT #{shape} #{fault} #{at} clean failure")

        {:differs, reasons} ->
          IO.puts("POINT #{shape} #{fault} #{at} DIFFERS #{inspect(reasons)}")
      end
    end
  end

  defp sample(n), do: Enum.uniq([1, div(n + 1, 2), n])

  # --- Isolation ---

  defp isolated(fun) do
    repo = SuperPi.Repo.active_repo()
    Sandbox.stop_leaked_machines()
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(repo, shared: true)

    if repo == SuperPi.Repo.SQLite, do: Ecto.Adapters.SQL.query!(repo, "PRAGMA foreign_keys = ON")

    :ets.delete_all_objects(:super_pi_doc_cache)
    :ets.delete_all_objects(:super_pi_deferred_pending)
    SuperPi.Testing.Id.install(0, global: true)

    try do
      fun.()
    after
      Application.delete_env(:super_pi, :subagent_machine_opts)
      Sandbox.await_quiet()
      Sandbox.stop_leaked_machines()
      Ecto.Adapters.SQL.Sandbox.stop_owner(owner)
    end
  end

  # --- Tests ---

  describe "the fault point" do
    test "finds the table of a write statement and ignores the rest" do
      assert FaultPoint.write_table("INSERT INTO \"entries\" (\"data\") VALUES (?1)") == "entries"
      assert FaultPoint.write_table("UPDATE \"tasks\" AS t0 SET \"status\" = $1") == "tasks"

      assert FaultPoint.write_table("DELETE FROM document_revisions AS d0 WHERE 1") ==
               "document_revisions"

      assert FaultPoint.write_table("INSERT INTO record_ids (name, seq) VALUES ('g', 1)") ==
               "record_ids"

      assert FaultPoint.write_table("SELECT * FROM \"entries\"") == nil
      assert FaultPoint.write_table("begin") == nil
    end

    test "a counting run counts the writes of a turn and fires nothing" do
      clean = run(:text, [])
      assert clean.writes > 0
      assert clean.fired == 0
      assert clean.status == "completed"
      assert clean.invariants == []
    end

    for fault <- @faults do
      test "a #{fault} at the first write fires once and the run settles" do
        clean = run(:text, [])
        result = run(:text, at: 1, fault: unquote(fault))
        assert result.fired == 1
        assert result.settled?
        assert result.invariants == []
        assert clean.fired == 0
      end
    end
  end

  describe "sampled points" do
    for shape <- @shapes, fault <- @faults do
      test "#{shape} with #{fault}: first, middle and last write" do
        sweep(unquote(shape), unquote(fault), &sample/1)
      end
    end
  end

  describe "full sweep" do
    @describetag :sweep
    @describetag timeout: :infinity

    for shape <- @shapes, fault <- @faults do
      test "#{shape} with #{fault}: every write" do
        sweep(unquote(shape), unquote(fault), &Enum.to_list(1..&1))
      end
    end
  end

  # The differences of the sweep. Each test is the plain wish for one write index, and fails
  # today. The indexes count the writes on SQLite, the default backend, and drift when a write is
  # added or removed: look the point up again in the sweep then (`make test-sweep`).
  if SuperPi.Repo.active_repo() == SuperPi.Repo.SQLite do
    describe "known defects" do
      @describetag :known_bug

      @defects [
        {"text, kill at write 27: the answer of a machine that died after storing it is not stored twice",
         :text, :process, 27, :equivalent},
        {"tool, kill at write 46: the answer of a machine that died after storing it is not stored twice",
         :tool, :process, 46, :equivalent},
        {"parallel tools, database error at write 50: the answer is not stored twice", :parallel,
         :sqlite_error, 50, :equivalent},
        {"subagent, kill at write 72: the answer is not stored twice", :subagent, :process, 72,
         :equivalent},
        {"subagent, kill at write 30: a parent that restarts while its child settles still gets the child's summary",
         :subagent, :process, 30, :equivalent},
        {"subagent, database error at write 40: the parent still gets the child's summary",
         :subagent, :sqlite_error, 40, :equivalent},
        {"subagent, database error at write 58: the parent keeps a result for its tool call",
         :subagent, :sqlite_error, 58, :equivalent},
        {"text, kill at write 20: a resumed turn does not publish turn_started twice", :text,
         :process, 20, :grammar},
        {"tool, kill at write 30: a resumed turn does not publish turn_started twice", :tool,
         :process, 30, :grammar},
        {"parallel tools, kill at write 30: a resumed turn does not publish turn_started twice",
         :parallel, :process, 30, :grammar},
        {"subagent, kill at write 20: a resumed turn does not publish turn_started twice",
         :subagent, :process, 20, :grammar}
      ]

      for {name, shape, fault, at, wish} <- @defects do
        test name do
          assert_wish(unquote(shape), unquote(fault), unquote(at), unquote(wish))
        end
      end
    end

    # Fixed: the same wishes, now part of the default suite.
    describe "fixed defects" do
      @fixed [
        {"subagent, kill at write 39: the turn is not left waiting for a child that never settles",
         :subagent, :process, 39, :equivalent},
        {"subagent, database error at write 51: the turn does not stay in completing", :subagent,
         :sqlite_error, 51, :equivalent},
        {"subagent, database error at write 64: the turn is not left waiting for a child that never settles",
         :subagent, :sqlite_error, 64, :equivalent}
      ]

      for {name, shape, fault, at, wish} <- @fixed do
        test name do
          assert_wish(unquote(shape), unquote(fault), unquote(at), unquote(wish))
        end
      end

      # R27. The first run of this test found a revision with a seq above the counter in about 1 of
      # 15 runs. The writes were sound: the check read the counter, a restarted machine committed,
      # and the check then read the new rows (`SuperPi.Durable.Invariants`). The test runs each of
      # the two points forty times.
      test "text, database error at writes 7 and 9: no revision has a seq above the counter" do
        for at <- [7, 9], _try <- 1..40 do
          result = run(:text, at: at, fault: :sqlite_error)
          assert result.fired >= 1

          refute Enum.any?(result.invariants, &match?({:seq_beyond_counter, _}, &1)),
                 "write #{at}: #{inspect(result.invariants)}"
        end
      end
    end

    # The run at a write index is not always the same: a point that depends on timing can pass
    # once. A wish that holds for five runs in a row counts as fixed.
    defp assert_wish(shape, fault, at, wish) do
      clean = clean_run(shape, fault)

      for _try <- 1..5 do
        result = run(shape, at: at, fault: fault)
        assert result.fired >= 1, "no fault fired at write #{at}"

        case wish do
          :grammar ->
            assert result.grammar == []

          :equivalent ->
            refute match?({:differs, _}, classify(clean, result)),
                   "differs: #{inspect(classify(clean, result))}"
        end
      end
    end
  end
end
