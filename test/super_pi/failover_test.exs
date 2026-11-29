defmodule SuperPi.FailoverTest do
  @moduledoc """
  A machine that starts after a crash or a node failure resumes the turn that was running.
  (The multi-node version of this is in `test/super_pi/cluster_test.exs`.)
  """
  use SuperPi.DataCase, async: false

  # The durable invariants hold when each test ends (`SuperPi.Testing.Invariants`).
  @moduletag :invariants

  import Ecto.Query
  import SuperPi.Testing.Wait, only: [eventually: 2]

  alias SuperPi.Conversation.{Locator, Machine}
  alias SuperPi.Durable.{Storage, TaskEngine}
  alias SuperPi.Durable.Schemas.{Entry, Task}
  alias SuperPi.TestSupport.Faults

  # A conversation with a user message and a generation task that was running on `owner_node`.
  defp interrupted(owner_node) do
    conv = Storage.create_conversation!(agent: %{"model" => "m"})

    Storage.append_entry!(conv.id, "pi.message", %{
      "role" => "user",
      "content" => [%{"type" => "text", "text" => "finish this"}]
    })

    {:ok, task} = TaskEngine.create_task(conv.id, "pi.generation", %{"prompt" => "finish this"})
    {:ok, _} = TaskEngine.start_task(task.id)
    Repo.update_all(from(t in Task, where: t.id == ^task.id), set: [owner_node: owner_node])
    {conv, task}
  end

  defp start(conv, extra \\ []) do
    me = self()

    responder = fn payload, _ctx ->
      send(me, {:responder, inspect(payload.messages)})
      {:ok, Faults.text_msg("resumed answer")}
    end

    opts = [extensions: [], llm_responder: responder] ++ extra
    {:ok, pid} = Locator.ensure_started(conv.id, opts, restart: :temporary, supervision: :local)
    pid
  end

  defp await_status(task_id, status) do
    eventually(
      fn ->
        task = Repo.get!(Task, task_id)
        task.status == status && task
      end,
      timeout: 5_000,
      message: "task #{task_id} to be #{status}"
    )
  end

  defp assistant_texts(conv) do
    Repo.all(
      from(e in Entry,
        where: e.conversation_id == ^conv.id and e.kind == "pi.message",
        order_by: [asc: e.seq]
      )
    )
    |> Enum.map(& &1.data)
    |> Enum.filter(&(&1["role"] == "assistant"))
    |> Enum.flat_map(& &1["content"])
    |> Enum.map(& &1["text"])
  end

  test "start_task records the node" do
    conv = Storage.create_conversation!()
    {:ok, task} = TaskEngine.create_task(conv.id, "pi.generation")
    {:ok, running} = TaskEngine.start_task(task.id)
    assert running.owner_node == Atom.to_string(node())
  end

  test "a running task of this node (a crashed machine) is resumed and completed" do
    {conv, task} = interrupted(Atom.to_string(node()))
    start(conv)

    done = await_status(task.id, "completed")
    assert done.attempt == 1
    assert assistant_texts(conv) == ["resumed answer"]
    assert_received {:responder, messages}
    assert messages =~ "finish this"
  end

  test "a task of a node that is gone is resumed" do
    {conv, task} = interrupted("ghost@nowhere.invalid")
    start(conv)
    await_status(task.id, "completed")
    assert assistant_texts(conv) == ["resumed answer"]
  end

  test "a task with no recorded owner (older data) is resumed" do
    {conv, task} = interrupted(nil)
    start(conv)
    await_status(task.id, "completed")
  end

  test "a task that was already pending is resumed" do
    conv = Storage.create_conversation!()

    Storage.append_entry!(conv.id, "pi.message", %{
      "role" => "user",
      "content" => [%{"type" => "text", "text" => "q"}]
    })

    {:ok, task} = TaskEngine.create_task(conv.id, "pi.generation", %{"prompt" => "q"})
    start(conv)
    await_status(task.id, "completed")
  end

  test "a task over its restart limit fails instead of looping" do
    {conv, task} = interrupted(Atom.to_string(node()))
    Repo.update_all(from(t in Task, where: t.id == ^task.id), set: [attempt: 5, restart_limit: 5])
    start(conv)

    failed = await_status(task.id, "failed")
    assert failed.result["error"] == "restart_limit_exceeded"
    assert assistant_texts(conv) == []
  end

  test "resuming can be turned off" do
    Application.put_env(:super_pi, :resume_pending_turns, false)
    on_exit(fn -> Application.delete_env(:super_pi, :resume_pending_turns) end)

    {conv, task} = interrupted(Atom.to_string(node()))
    pid = start(conv)
    # Recovery runs before the machine accepts its first call, so :idle means it had its chance.
    SuperPi.Testing.Wait.await_state(pid, :idle)

    assert Repo.get!(Task, task.id).status == "pending"
    assert assistant_texts(conv) == []
  end

  test "a child task is not resumed as a turn" do
    conv = Storage.create_conversation!()
    {:ok, parent} = TaskEngine.create_task(conv.id, "pi.generation")
    {:ok, _} = TaskEngine.start_task(parent.id)
    {:ok, child} = TaskEngine.create_task(conv.id, "pi.generation", %{}, owner_task_id: parent.id)

    refute TaskEngine.next_pending_generation(conv.id) &&
             TaskEngine.next_pending_generation(conv.id).id == child.id
  end

  test "after the resumed turn the conversation takes new input" do
    {conv, task} = interrupted(Atom.to_string(node()))
    pid = start(conv)
    await_status(task.id, "completed")

    assert {:ok, _} = Machine.submit(pid, "and now this", timeout: 10_000)
    assert assistant_texts(conv) == ["resumed answer", "resumed answer"]
  end

  describe "fencing" do
    alias SuperPi.Testing.LedgerTool
    alias SuperPi.Testing.Membership, as: FakeMembership

    # A turn whose first machine parks in the tool, then is partitioned away: the other side no
    # longer sees its node, resets its task and starts the task again. The first machine is alive
    # and does not know. Once it goes on, its writes must not land.
    test "R1: a fenced machine cannot append or complete after its task was reset" do
      FakeMembership.install!([:other@host])
      ledger = LedgerTool.new()
      conv = Storage.create_conversation!(agent: %{"model" => "m"})

      responder = fn payload, _ctx ->
        if Enum.any?(payload.messages, &(&1["role"] == "tool")),
          do: {:ok, Faults.text_msg("answer of the fenced machine")},
          else: {:ok, Faults.tool_call_msg("call_1", "ledger_apply", %{"key" => "r1"})}
      end

      {:ok, first} =
        Locator.ensure_started(
          conv.id,
          [
            extensions: [LedgerTool.extension(ledger, block: {:before_effect, self()})],
            llm_responder: responder
          ],
          restart: :temporary,
          supervision: :local
        )

      submit =
        Elixir.Task.async(fn ->
          try do
            Machine.submit(first, "go", timeout: 10_000)
          catch
            :exit, reason -> {:exit, reason}
          end
        end)

      assert_receive {:ledger_blocked, :before_effect, "r1", tool_pid}, 5_000

      # The first machine runs on "other@host", which the second side cannot see.
      [task] = Repo.all(from(t in Task, where: t.conversation_id == ^conv.id))
      Repo.update_all(from(t in Task, where: t.id == ^task.id), set: [owner_node: "other@host"])
      FakeMembership.set_nodes([])

      assert [%{status: "pending", attempt: 1}] = TaskEngine.reconcile_on_open!(conv.id)
      assert {:ok, %{status: "running", attempt: 1}} = TaskEngine.start_task(task.id)

      send(tool_pid, :release)
      Elixir.Task.await(submit, 10_000)

      eventually(
        fn -> not Process.alive?(first) or match?({:idle, _}, Machine.get_state(first)) end,
        message: "the first machine to finish its turn"
      )

      after_task = Repo.get!(Task, task.id)

      assert after_task.status == "running" and after_task.attempt == 1,
             "R1: the fenced machine completed a task that attempt 1 owns " <>
               "(status #{after_task.status}, attempt #{after_task.attempt}); " <>
               "TaskEngine.complete_task/2 and checkpoint_task/3 check no owner or attempt"

      refute "answer of the fenced machine" in assistant_texts(conv),
             "R1: the fenced machine appended an assistant entry to the shared history; " <>
               "Storage.append_entry!/4 checks no owner or attempt"
    end

    test "the fenced machine stops with reason :fenced, emits telemetry and leaves the history alone" do
      FakeMembership.install!([:other@host])
      ledger = LedgerTool.new()
      conv = Storage.create_conversation!(agent: %{"model" => "m"})
      handler = "fenced-#{System.unique_integer([:positive])}"
      me = self()

      :telemetry.attach(
        handler,
        [:super_pi, :task, :fenced],
        fn _event, measurements, meta, _ -> send(me, {:fenced, measurements, meta}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      responder = fn payload, _ctx ->
        if Enum.any?(payload.messages, &(&1["role"] == "tool")),
          do: {:ok, Faults.text_msg("answer of the fenced machine")},
          else: {:ok, Faults.tool_call_msg("call_1", "ledger_apply", %{"key" => "r1"})}
      end

      {:ok, first} =
        Locator.ensure_started(
          conv.id,
          [
            extensions: [LedgerTool.extension(ledger, block: {:before_effect, self()})],
            llm_responder: responder
          ],
          restart: :temporary,
          supervision: :local
        )

      ref = Process.monitor(first)

      Elixir.Task.start(fn ->
        try do
          Machine.submit(first, "go", timeout: 10_000)
        catch
          :exit, _ -> :ok
        end
      end)

      assert_receive {:ledger_blocked, :before_effect, "r1", tool_pid}, 5_000

      [task] = Repo.all(from(t in Task, where: t.conversation_id == ^conv.id))
      assert task.lease != nil

      Repo.update_all(from(t in Task, where: t.id == ^task.id), set: [owner_node: "other@host"])
      FakeMembership.set_nodes([])

      assert [%{status: "pending", lease: nil}] = TaskEngine.reconcile_on_open!(conv.id)
      assert {:ok, %{status: "running", lease: new_lease}} = TaskEngine.start_task(task.id)
      assert new_lease != task.lease

      entries_at_takeover = entry_count(conv)

      send(tool_pid, :release)

      assert_receive {:DOWN, ^ref, :process, ^first, :fenced}, 5_000
      assert_receive {:fenced, %{count: 1}, %{task_id: task_id, source: source}}
      assert task_id == task.id
      assert source in [:task, :entry]

      assert entry_count(conv) == entries_at_takeover
      assert %{status: "running", lease: ^new_lease} = Repo.get!(Task, task.id)
    end
  end

  defp entry_count(conv),
    do: Repo.one(from(e in Entry, where: e.conversation_id == ^conv.id, select: count(e.id)))
end
