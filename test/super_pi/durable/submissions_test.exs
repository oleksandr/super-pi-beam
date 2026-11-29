defmodule SuperPi.Durable.SubmissionsTest do
  use SuperPi.DataCase, async: false

  # The durable invariants hold when each test ends (`SuperPi.Testing.Invariants`).
  @moduletag :invariants

  import Ecto.Query

  alias SuperPi.Durable.{Lease, Storage, Submissions, TaskEngine}
  alias SuperPi.Durable.Schemas.{Entry, Submission}
  alias SuperPi.Durable.Schemas.Task, as: TaskSchema

  @content [%{"type" => "text", "text" => "pay"}]

  defp counts(conv_id) do
    count = fn schema ->
      length(Repo.all(from(r in schema, where: r.conversation_id == ^conv_id)))
    end

    %{entries: count.(Entry), tasks: count.(TaskSchema), rows: count.(Submission)}
  end

  setup do
    %{conv: Storage.create_conversation!()}
  end

  test "place_turn stores the entry, a running task and the submission row together", %{
    conv: conv
  } do
    assert {:ok, %{task: task, entry: entry}} =
             Submissions.place_turn(conv.id, "req-1", @content, "pay")

    assert task.status == "running"
    assert Lease.held(task.id) == task.lease

    assert %{status: "placed", entry_id: entry_id, payload: %{"task_id" => task_id}} =
             Submissions.existing(conv.id, "req-1")

    assert {entry_id, task_id} == {entry.id, task.id}
    assert %{entries: 1, tasks: 1, rows: 1} = counts(conv.id)
  end

  test "a second place_turn with the same request_id stores nothing", %{conv: conv} do
    assert {:ok, %{task: task}} = Submissions.place_turn(conv.id, "req-1", @content, "pay")
    before = counts(conv.id)

    assert {:duplicate, %Submission{payload: %{"task_id" => id}}} =
             Submissions.place_turn(conv.id, "req-1", @content, "pay")

    assert id == task.id
    assert counts(conv.id) == before
  end

  test "without a request_id every call stores a turn and no row", %{conv: conv} do
    assert {:ok, %{task: first}} = Submissions.place_turn(conv.id, nil, @content, "a")
    TaskEngine.complete_task(first.id)
    assert {:ok, _} = Submissions.place_turn(conv.id, nil, @content, "b")

    assert %{entries: 2, tasks: 2, rows: 0} = counts(conv.id)
  end

  test "the database refuses a second row for one (conversation, request_id)", %{conv: conv} do
    assert {:ok, _} = Submissions.place_turn(conv.id, "req-1", @content, "pay")

    attrs = %{
      conversation_id: conv.id,
      request_id: "req-1",
      status: "placed",
      created_seq: 1,
      updated_seq: 1
    }

    assert_raise Ecto.ConstraintError, fn ->
      %Submission{} |> Submission.changeset(attrs) |> Repo.insert!()
    end
  end

  describe "outcome/1" do
    test "a completed turn gives its assistant message", %{conv: conv} do
      {:ok, %{task: task}} = Submissions.place_turn(conv.id, "req-1", @content, "pay")
      reply = %{"role" => "assistant", "content" => [%{"type" => "text", "text" => "paid"}]}
      {:ok, _} = TaskEngine.complete_task(task.id, %{"assistantMessage" => reply})

      assert {:ok, ^reply} = conv.id |> Submissions.existing("req-1") |> Submissions.outcome()
    end

    test "a turn that did not complete gives an error that names its status", %{conv: conv} do
      {:ok, %{task: task}} = Submissions.place_turn(conv.id, "req-1", @content, "pay")
      {:ok, _} = TaskEngine.fail_task(task.id, "boom")

      assert {:error, message} = conv.id |> Submissions.existing("req-1") |> Submissions.outcome()
      assert message =~ "req-1" and message =~ "failed"
    end
  end
end
