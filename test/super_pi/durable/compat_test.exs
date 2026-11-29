defmodule SuperPi.Durable.CompatTest do
  @moduledoc """
  Durable state written by an older version keeps working (T24).

  `test/fixtures/durable/vN/*.json` are snapshots of the durable tables (see
  `SuperPi.Testing.Snapshot`). Each snapshot holds one conversation shape, built with the real
  code and exported once: `idle`, `mid_tool` (a running turn with an open tool call), `sleeping`
  (a provider backoff), `awaiting_children`, `compacted` and `forked`. `mid_tool_prelease` is
  `mid_tool` without the `lease` and `lease_expires_ms` columns, as a task looks that a version
  before migration 20261030000005 wrote.

  For every snapshot of every version directory the test imports the rows into an empty database,
  starts the machine through `Locator.ensure_started!/3`, completes the turn with a scripted
  model, and checks the transcript, the task status and the basic invariants of the rows.

  ## Rules

  * A snapshot is never edited. `manifest.json` of a version holds the SHA-256 of every file, and
    the integrity tests fail when a file on disk differs, is missing or is not listed.
  * `REGENERATE_SNAPSHOTS=1 mix test test/super_pi/durable/compat_test.exs` builds the shapes
    again with the current code and writes them to a NEW directory (the next free `vN`). It never
    writes into an existing directory. Commit the new directory; the old ones stay as they are,
    because they stand for data that exists in the field.
  """
  use SuperPi.DataCase, async: false

  import Ecto.Query
  import SuperPi.Testing.Wait, only: [await_state: 2, eventually: 2]

  alias SuperPi.Conversation.{Locator, Machine}
  alias SuperPi.Durable.TaskEngine
  alias SuperPi.Durable.Schemas.{Conversation, Entry}
  alias SuperPi.Durable.Schemas.Task, as: TaskSchema
  alias SuperPi.Plugins.Subagent
  alias SuperPi.TestSupport.Faults
  alias SuperPi.Testing.Snapshot

  @root Path.expand("../../fixtures/durable", __DIR__)
  @shapes ~w(idle mid_tool mid_tool_prelease sleeping awaiting_children compacted forked)
  @ghost_node "ghost@nowhere.invalid"

  @versions (case File.ls(@root) do
               {:ok, names} ->
                 names
                 |> Enum.filter(&String.match?(&1, ~r/^v\d+$/))
                 |> Enum.sort_by(&(&1 |> String.trim_leading("v") |> String.to_integer()))

               {:error, _} ->
                 []
             end)

  @regenerate System.get_env("REGENERATE_SNAPSHOTS") == "1"

  # --- Integrity of the files ---

  describe "fixture files" do
    test "version 1 holds every shape" do
      for shape <- @shapes do
        assert File.exists?(Path.join([@root, "v1", "#{shape}.json"])),
               "v1/#{shape}.json is missing"
      end
    end

    for version <- @versions do
      test "#{version}: the manifest lists every file with its SHA-256, and no file changed" do
        dir = Path.join(@root, unquote(version))
        manifest = dir |> Path.join("manifest.json") |> File.read!() |> Jason.decode!()

        on_disk =
          dir |> File.ls!() |> Enum.filter(&String.ends_with?(&1, ".json")) |> Enum.sort()

        expected = manifest["files"] |> Map.keys() |> Kernel.++(["manifest.json"]) |> Enum.sort()
        assert on_disk == expected, "the files of #{unquote(version)} and its manifest differ"

        for {file, sha} <- manifest["files"] do
          actual = sha256(Path.join(dir, file))

          assert actual == sha,
                 "#{unquote(version)}/#{file} was changed. A snapshot is never edited: " <>
                   "restore it from git, and use REGENERATE_SNAPSHOTS=1 for a new version."
        end

        assert manifest["version"] == unquote(version)
      end

      test "#{version}: every snapshot carries its schema and migration version" do
        dir = Path.join(@root, unquote(version))

        for file <- File.ls!(dir), file != "manifest.json", String.ends_with?(file, ".json") do
          snapshot = dir |> Path.join(file) |> File.read!() |> Jason.decode!()
          assert is_integer(snapshot["schema_version"])
          assert snapshot["migration_version"] =~ ~r/^\d{14}$/
          assert snapshot["migration_version"] <= Snapshot.latest_migration_version()
          assert is_integer(snapshot["root_conversation_id"])
        end
      end
    end

    test "a task row written before the lease migration has no lease columns" do
      snapshot = read("v1", "mid_tool_prelease")

      assert [task] = Enum.filter(snapshot["tables"]["tasks"], &(&1["status"] == "running"))
      refute Map.has_key?(task, "lease")
      refute Map.has_key?(task, "lease_expires_ms")
    end
  end

  # --- Every snapshot loads and its turn completes ---

  for version <- @versions, shape <- @shapes do
    test "#{version}/#{shape} loads and completes" do
      version = unquote(version)
      shape = unquote(shape)

      if File.exists?(Path.join([@root, version, "#{shape}.json"])) do
        run_shape(unquote(String.to_atom(shape)), read(version, shape))
      else
        # A later version may drop a shape. Its manifest must not list it then.
        refute Map.has_key?(read_manifest(version)["files"], "#{shape}.json")
      end
    end
  end

  defp read(version, shape) do
    [@root, version, "#{shape}.json"] |> Path.join() |> File.read!() |> Jason.decode!()
  end

  defp read_manifest(version) do
    [@root, version, "manifest.json"] |> Path.join() |> File.read!() |> Jason.decode!()
  end

  defp sha256(path), do: :crypto.hash(:sha256, File.read!(path)) |> Base.encode16(case: :lower)

  # Starts the machine of `conv_id` the way the gateway does. `llm` is the scripted model.
  defp start_machine!(conv_id, llm, extensions \\ []) do
    Locator.ensure_started!(conv_id, extensions, runtime_overrides: [llm_responder: llm])
  end

  # A model that records each request and answers `text`.
  defp answering(text, opts \\ []) do
    me = self()

    fn payload, ctx ->
      send(me, {:request, payload.messages, ctx})
      if opts[:before], do: opts[:before].(payload, ctx)
      {:ok, Faults.text_msg(text)}
    end
  end

  defp texts(conv_id, role) do
    Repo.all(
      from(e in Entry,
        where: e.conversation_id == ^conv_id and e.kind == "pi.message",
        order_by: [asc: e.id]
      )
    )
    |> Enum.map(& &1.data)
    |> Enum.filter(&(&1["role"] == role))
    |> Enum.flat_map(fn data ->
      case data["content"] do
        items when is_list(items) -> for %{"text" => t} <- items, do: t
        text when is_binary(text) -> [text]
      end
    end)
  end

  defp status(task_id), do: Repo.get!(TaskSchema, task_id).status

  defp tasks(conv_id, kind),
    do: Repo.all(from(t in TaskSchema, where: t.conversation_id == ^conv_id and t.kind == ^kind))

  defp generation!(conv_id), do: conv_id |> tasks("pi.generation") |> List.last()

  defp await_completed(task_id) do
    eventually(fn -> status(task_id) == "completed" end,
      timeout: 10_000,
      message: "task #{task_id} to complete (it is #{status(task_id)})"
    )
  end

  defp history_text(messages), do: inspect(messages, limit: :infinity, printable_limit: :infinity)

  # --- The six shapes (import, resume, assert) ---

  defp run_shape(shape, snapshot) do
    Snapshot.import!(snapshot)
    conv_id = snapshot["root_conversation_id"]
    assert Repo.get!(Conversation, conv_id)
    run(shape, conv_id)
    assert_sane!()
  end

  defp run(:idle, conv_id) do
    before = texts(conv_id, "assistant")
    assert before != []
    pid = start_machine!(conv_id, answering("answer after the upgrade"))

    assert {:ok, _} = Machine.submit(pid, "and a new question", timeout: 10_000)
    await_completed(generation!(conv_id).id)

    assert texts(conv_id, "assistant") == before ++ ["answer after the upgrade"]
    assert_received {:request, messages, _ctx}
    assert history_text(messages) =~ "and a new question"
    assert Enum.all?(tasks(conv_id, "pi.generation"), &(&1.status == "completed"))
  end

  defp run(shape, conv_id) when shape in [:mid_tool, :mid_tool_prelease] do
    [task] = tasks(conv_id, "pi.generation")
    assert task.status == "running"
    assert task.owner_node == @ghost_node
    assert texts(conv_id, "assistant") == []

    start_machine!(conv_id, answering("recovered after the lost tool"))

    done = await_completed(task.id) && Repo.get!(TaskSchema, task.id)
    assert done.attempt == 1
    assert texts(conv_id, "assistant") == ["recovered after the lost tool"]

    # The open tool call gets an answer, so a provider accepts the history.
    assert_received {:request, messages, _ctx}
    assert Enum.any?(messages, &(&1["role"] == "tool" and &1["tool_call_id"] == "call_1"))
  end

  defp run(:sleeping, conv_id) do
    [task] = tasks(conv_id, "pi.generation")
    assert task.status == "sleeping"
    assert task.state["llm_retries"] == 1
    # The wake time lies in the past of the real clock, and no wake job exists in this database.
    assert DateTime.compare(task.sleep_until, DateTime.utc_now()) == :lt

    start_machine!(conv_id, answering("awake again"))

    await_completed(task.id)
    assert texts(conv_id, "assistant") == ["awake again"]
    # The retry count of the first run reaches the provider call of the second.
    assert_received {:request, _messages, ctx}
    assert ctx.llm_retries == 1
  end

  defp run(:awaiting_children, conv_id) do
    [parent] = tasks(conv_id, "pi.generation")
    assert parent.status == "waiting"
    [child] = tasks(conv_id, "pi.subagent")
    assert child.status == "pending"

    pid = start_machine!(conv_id, answering("both children are done"), [{Subagent, []}])
    await_state(pid, :awaiting_children)
    assert status(parent.id) == "waiting"

    # The child's wake job is not in a snapshot. The child ends, and the parent wakes.
    {:ok, _} = TaskEngine.start_task(child.id)
    {:ok, _} = TaskEngine.complete_task(child.id, %{"summary" => "found it in lib/router.ex"})

    await_completed(parent.id)
    assert texts(conv_id, "assistant") == ["both children are done"]
    assert_received {:request, messages, _ctx}
    assert history_text(messages) =~ "found it in lib/router.ex"
  end

  defp run(:compacted, conv_id) do
    all = Repo.all(from(e in Entry, where: e.conversation_id == ^conv_id, order_by: e.id))
    assert Enum.any?(all, &(&1.kind == "pi.compaction"))
    pid = start_machine!(conv_id, answering("answer after compaction"))

    assert {:ok, _} = Machine.submit(pid, "one more", timeout: 10_000)
    await_completed(generation!(conv_id).id)

    assert_received {:request, [first | _] = messages, _ctx}
    assert history_text(first) =~ "compaction summary"
    # The compacted prefix is not sent again.
    refute history_text(messages) =~ "Question 1 "
    assert history_text(messages) =~ "one more"
  end

  defp run(:forked, conv_id) do
    fork = Repo.get!(Conversation, conv_id)
    assert fork.parent_conversation_id && fork.parent_entry_id
    parent_before = texts(fork.parent_conversation_id, "assistant")
    parent_entries = entry_count(fork.parent_conversation_id)
    pid = start_machine!(conv_id, answering("fork answer"))

    assert {:ok, _} = Machine.submit(pid, "continue the fork", timeout: 10_000)
    await_completed(generation!(conv_id).id)

    assert_received {:request, messages, _ctx}
    # The fork sees the history of its parent up to the fork point.
    assert history_text(messages) =~ "first question"
    assert history_text(messages) =~ "continue the fork"
    assert texts(conv_id, "assistant") |> List.last() == "fork answer"

    # The parent is not touched.
    assert texts(fork.parent_conversation_id, "assistant") == parent_before
    assert entry_count(fork.parent_conversation_id) == parent_entries
  end

  defp entry_count(conv_id),
    do: length(Repo.all(from(e in Entry, where: e.conversation_id == ^conv_id, select: e.id)))

  # Basic checks that hold for any database that the code can write (not the full `Invariants`).
  defp assert_sane! do
    await_quiet()
    entries = Repo.all(from(e in Entry, order_by: e.id))
    entry_ids = MapSet.new(entries, & &1.id)

    for {_conv, rows} <- Enum.group_by(entries, & &1.conversation_id) do
      seqs = Enum.map(rows, & &1.seq)

      assert seqs == Enum.sort(seqs) and seqs == Enum.uniq(seqs),
             "entry seq must increase with id"
    end

    for e <- entries, e.head_entry_id do
      assert e.head_entry_id in entry_ids, "entry #{e.id} points at a missing head"
    end

    convs = Repo.all(Conversation)
    conv_ids = MapSet.new(convs, & &1.id)

    for c <- convs, c.parent_conversation_id do
      assert c.parent_conversation_id in conv_ids
      assert c.parent_entry_id in entry_ids
    end

    for t <- Repo.all(TaskSchema), do: assert(t.attempt <= t.restart_limit)

    # The global sequence is at least the newest sequence number in any row.
    newest =
      Enum.max(
        [0 | Enum.map(entries, & &1.seq)] ++ Enum.map(Repo.all(TaskSchema), & &1.updated_seq)
      )

    assert Snapshot.export()["global_seq"] >= newest
  end

  # --- Regeneration: build every shape with the real code and write a new version ---

  if @regenerate do
    @next_version @versions
                  |> Enum.map(&(&1 |> String.trim_leading("v") |> String.to_integer()))
                  |> Enum.max(fn -> 0 end)
                  |> Kernel.+(1)

    describe "REGENERATE_SNAPSHOTS=1" do
      setup do
        {:ok, _clock} = SuperPi.Testing.Clock.start(utc: ~U[2026-03-08 06:00:00.000000Z])
        Process.flag(:trap_exit, true)
        :ok
      end

      @dir Path.join(@root, "v#{@next_version}")

      for shape <- ~w(idle mid_tool sleeping awaiting_children compacted forked) do
        test "build #{shape}" do
          root_id = build(String.to_existing_atom(unquote(shape)))
          write!(unquote(shape), root_id, simulate_loss(Snapshot.export()))
        end
      end

      test "build mid_tool_prelease" do
        root_id = build(:mid_tool)

        snapshot =
          Snapshot.export()
          |> simulate_loss()
          |> update_in(["tables", "tasks"], fn rows ->
            Enum.map(rows, &Map.drop(&1, ["lease", "lease_expires_ms"]))
          end)

        write!("mid_tool_prelease", root_id, snapshot)
      end
    end

    # The node that wrote the snapshot is gone: its tasks name a node nobody can see.
    defp simulate_loss(snapshot) do
      update_in(snapshot, ["tables", "tasks"], fn rows ->
        Enum.map(rows, fn
          %{"status" => "running"} = row -> %{row | "owner_node" => @ghost_node}
          row -> row
        end)
      end)
    end

    defp write!(shape, root_id, snapshot) do
      File.mkdir_p!(@dir)
      path = Path.join(@dir, "#{shape}.json")
      refute File.exists?(path), "#{path} exists. A snapshot is never overwritten."

      snapshot = Map.put(snapshot, "shape", shape) |> Map.put("root_conversation_id", root_id)
      File.write!(path, Jason.encode!(snapshot, pretty: true) <> "\n")
      write_manifest!()
    end

    defp write_manifest! do
      files =
        @dir
        |> File.ls!()
        |> Enum.filter(&(String.ends_with?(&1, ".json") and &1 != "manifest.json"))
        |> Enum.sort()
        |> Map.new(fn file ->
          {file, sha256(Path.join(@dir, file))}
        end)

      manifest = %{
        "version" => "v#{@next_version}",
        "schema_version" => Snapshot.schema_version(),
        "migration_version" => Snapshot.latest_migration_version(),
        "files" => files
      }

      File.write!(Path.join(@dir, "manifest.json"), Jason.encode!(manifest, pretty: true) <> "\n")
    end

    # --- Builders. Each runs in an empty database and returns the id of the conversation that
    # the compatibility test drives. ---

    defp start_machine_here!(conv_id, llm, extensions) do
      {:ok, pid} =
        Machine.start_link(conversation_id: conv_id, extensions: extensions, llm_responder: llm)

      pid
    end

    defp kill_machine!(pid) do
      Process.exit(pid, :kill)
      SuperPi.Testing.Wait.await_down(pid)
    end

    defp submit_async(pid, text, opts \\ []) do
      Elixir.Task.start(fn ->
        try do
          Machine.submit(pid, text, [timeout: 10_000] ++ opts)
        catch
          :exit, _ -> :gone
        end
      end)
    end

    defp flush!, do: SuperPi.Durable.DeferredFlusher.flush_now!()

    defp new_conversation!(agent \\ %{}) do
      SuperPi.Durable.Storage.create_conversation!(agent: Map.merge(%{"model" => "m"}, agent))
    end

    defp turn!(conv, text, answer) do
      pid = start_machine_here!(conv.id, fn _p, _c -> {:ok, Faults.text_msg(answer)} end, [])
      {:ok, _} = Machine.submit(pid, text, timeout: 10_000)
      eventually(fn -> status(generation!(conv.id).id) == "completed" end, timeout: 10_000)
      :gen_statem.stop(pid)
      Locator.await_gone(conv.id)
    end

    defp build(:idle) do
      conv = new_conversation!()

      pid =
        start_machine_here!(conv.id, fn _p, _c -> {:ok, Faults.text_msg("first answer")} end, [])

      {:ok, _} = Machine.submit(pid, "first question", timeout: 10_000, request_id: "req-1")
      eventually(fn -> status(generation!(conv.id).id) == "completed" end, timeout: 10_000)
      :gen_statem.stop(pid)
      Locator.await_gone(conv.id)
      flush!()
      conv.id
    end

    defp build(:mid_tool) do
      ledger = SuperPi.Testing.LedgerTool.new()
      conv = new_conversation!()

      responder = fn _payload, _ctx ->
        {:ok, Faults.tool_call_msg("call_1", "ledger_apply", %{"key" => "k"})}
      end

      pid =
        start_machine_here!(conv.id, responder, [
          SuperPi.Testing.LedgerTool.extension(ledger, block: {:before_effect, self()})
        ])

      submit_async(pid, "apply the key")
      assert_receive({:ledger_blocked, :before_effect, "k", tool_pid}, 5_000)

      # The machine dies with the tool call open and its task running.
      kill_machine!(pid)
      send(tool_pid, :release)
      SuperPi.Testing.Wait.await_down(tool_pid)
      flush!()
      conv.id
    end

    defp build(:sleeping) do
      conv = new_conversation!()
      responder = fn _payload, _ctx -> {:retry_after, 60_000} end
      pid = start_machine_here!(conv.id, responder, [])
      submit_async(pid, "hello there")

      eventually(fn -> status(generation!(conv.id).id) == "sleeping" end,
        timeout: 10_000,
        message: "the turn to sleep in backoff"
      )

      kill_machine!(pid)
      flush!()
      conv.id
    end

    defp build(:awaiting_children) do
      conv = new_conversation!(%{"executionMode" => "auto", "workspacePaths" => [File.cwd!()]})

      responder = fn _payload, _ctx ->
        {:ok,
         Faults.tool_call_msg("d1", "delegate_subagent", %{
           "role" => "scout",
           "prompt" => "where is the router?"
         })}
      end

      pid = start_machine_here!(conv.id, responder, [{Subagent, []}])
      submit_async(pid, "delegate please")
      await_state(pid, :awaiting_children)
      kill_machine!(pid)
      flush!()
      conv.id
    end

    defp build(:compacted) do
      conv = new_conversation!()

      for i <- 1..6 do
        SuperPi.Durable.Storage.append_entry!(conv.id, "pi.message", %{
          "role" => "user",
          "content" => [
            %{"type" => "text", "text" => "Question #{i} " <> String.duplicate("x", 100)}
          ]
        })

        SuperPi.Durable.Storage.append_entry!(conv.id, "pi.message", %{
          "role" => "assistant",
          "content" => [
            %{"type" => "text", "text" => "Answer #{i} " <> String.duplicate("y", 100)}
          ]
        })
      end

      {:ok, %{compacted_count: n}} =
        SuperPi.Compaction.compact!(conv.id, :threshold, keep_recent_tokens: 100)

      true = n > 0
      flush!()
      conv.id
    end

    defp build(:forked) do
      parent = new_conversation!()
      turn!(parent, "first question", "first answer")

      last_assistant =
        Repo.one!(
          from(e in Entry,
            where: e.conversation_id == ^parent.id and e.kind == "pi.message",
            order_by: [desc: e.id],
            limit: 1
          )
        )

      fork = SuperPi.Durable.Storage.fork_conversation!(parent.id, last_assistant.id)
      flush!()
      fork.id
    end
  end
end
