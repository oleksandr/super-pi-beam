defmodule SuperPi.Durable.Submissions do
  @moduledoc """
  Stores one submit as one transaction (`R5`, `R23`).

  `place_turn/4` appends the user entry, creates the generation task, starts it and, when the
  caller gave a `request_id`, writes a `submissions` row. All four writes commit together or not
  at all, so a failure never leaves a user message without a task.

  The row is unique on `(conversation_id, request_id)`. A second submit with the same
  `request_id` stores nothing and gets `{:duplicate, submission}`. `outcome/1` turns that row
  into the reply of the first turn: the assistant message of its task, or an error when the
  task did not complete. A submit without a `request_id` writes no row.

  The row stays `"placed"`. The task holds the outcome.
  """

  import Ecto.Query, only: [from: 2]

  alias SuperPi.Durable.{Lease, Storage, TaskEngine}
  alias SuperPi.Durable.Schemas.Submission
  alias SuperPi.Durable.Schemas.Task, as: TaskSchema
  alias SuperPi.Repo

  @type placed :: %{task: TaskSchema.t(), entry: SuperPi.Durable.Schemas.Entry.t()}

  @doc """
  Stores a submit and starts its turn. `content` is the list of content items of the user entry.
  `prompt` is the task input.

  Returns `{:ok, %{task: running_task, entry: entry}}`, `{:duplicate, submission}` when
  `request_id` was stored before, or `{:error, reason}` with nothing stored. The calling process
  holds the lease of the new task (`SuperPi.Durable.Lease`), as after
  `TaskEngine.start_task(id, hold: true)`.
  """
  @spec place_turn(integer(), String.t() | nil, [map()], String.t()) ::
          {:ok, placed()} | {:duplicate, Submission.t()} | {:error, term()}
  def place_turn(conversation_id, request_id, content, prompt) do
    result =
      Storage.commit(
        fn seq ->
          with nil <- existing(conversation_id, request_id) do
            store!(conversation_id, request_id, content, prompt, seq)
          else
            %Submission{} = submission -> Repo.active_repo().rollback({:duplicate, submission})
          end
        end,
        drain: {:conversation, conversation_id}
      )

    case result do
      # `Storage.commit/1` returns the bare result on success and `{:error, reason}` on rollback.
      %{task: task} = placed ->
        Lease.hold(conversation_id, task.id, task.lease)
        {:ok, placed}

      {:error, {:duplicate, submission}} ->
        {:duplicate, submission}

      {:error, :duplicate_race} ->
        {:duplicate, existing(conversation_id, request_id)}

      {:error, {:fenced, task_id}} ->
        Lease.fenced!(task_id, :entry)

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc "The submission stored for `request_id`, or `nil`. Always `nil` for a `nil` id."
  @spec existing(integer(), String.t() | nil) :: Submission.t() | nil
  def existing(_conversation_id, nil), do: nil

  def existing(conversation_id, request_id) do
    Repo.one(
      from(s in Submission,
        where: s.conversation_id == ^conversation_id and s.request_id == ^request_id
      )
    )
  end

  @doc """
  The reply for a duplicate submit: `{:ok, assistant_message}` when the first turn completed,
  else `{:error, message}` that names the status of the first turn.
  """
  @spec outcome(Submission.t()) :: {:ok, term()} | {:error, String.t()}
  def outcome(%Submission{payload: payload, request_id: request_id}) do
    task = payload |> Map.get("task_id") |> then(&(&1 && Repo.get(TaskSchema, &1)))

    case task do
      %TaskSchema{status: "completed", result: result} ->
        {:ok,
         Map.get(result || %{}, "assistantMessage") || %{"role" => "assistant", "content" => []}}

      %TaskSchema{status: status} ->
        {:error, "request #{request_id} was submitted before and its turn is #{status}"}

      nil ->
        {:error, "request #{request_id} was submitted before and its turn is gone"}
    end
  end

  defp store!(conversation_id, request_id, content, prompt, seq) do
    entry =
      Storage.insert_entry!(conversation_id, seq, "pi.message", %{
        "role" => "user",
        "content" => content
      })

    # `start_task` here takes no lease hold: a rollback after it must not leave a stale lease
    # in the process dictionary. `place_turn/4` holds it after the commit.
    task =
      with {:ok, created} <-
             TaskEngine.create_task(conversation_id, "pi.generation", %{"prompt" => prompt}),
           {:ok, running} <- TaskEngine.start_task(created.id) do
        running
      else
        {:error, reason} -> Repo.active_repo().rollback(reason)
      end

    if request_id, do: insert_submission!(conversation_id, request_id, entry, task, seq)

    %{task: task, entry: entry}
  end

  # `on_conflict: :nothing` covers two machines of one conversation (split brain). The unique
  # index decides, and the loser rolls back its entry and task.
  defp insert_submission!(conversation_id, request_id, entry, task, seq) do
    row =
      %Submission{}
      |> Submission.changeset(%{
        conversation_id: conversation_id,
        request_id: request_id,
        kind: "input",
        when_busy: "follow_up",
        status: "placed",
        entry_id: entry.id,
        payload: %{"task_id" => task.id},
        created_seq: seq,
        updated_seq: seq
      })
      |> Repo.insert!(on_conflict: :nothing, conflict_target: [:conversation_id, :request_id])

    if is_nil(row.id), do: Repo.active_repo().rollback(:duplicate_race)
    row
  end
end
