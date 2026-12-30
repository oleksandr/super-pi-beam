defmodule SuperPi.Durable.Schemas.Task do
  @moduledoc """
  Persisted durable task state machine managed with `Fsmx` (`REQ-FSM-01`..`REQ-FSM-05`).
  """
  use Ecto.Schema
  import Ecto.Changeset

  @transitions %{
    "pending" => ["running", "aborted", "cancelled", "orphaned", "failed"],
    "running" => [
      "pending",
      "running",
      "waiting",
      "sleeping",
      "completing",
      "completed",
      "failed",
      "aborted",
      "cancelled"
    ],
    "waiting" => [
      "pending",
      "running",
      "completing",
      "completed",
      "failed",
      "aborted",
      "cancelled",
      "orphaned"
    ],
    "sleeping" => ["pending", "running", "failed", "aborted", "cancelled", "orphaned"],
    "completing" => ["completed", "failed", "aborted"]
  }

  use Fsmx.Struct,
    state_field: :status,
    transitions: @transitions

  @type t :: %__MODULE__{}

  schema "tasks" do
    field(:conversation_id, :integer)
    field(:owner_task_id, :integer)
    field(:kind, :string)
    field(:status, :string, default: "pending")
    field(:phase, :string, default: "init")
    field(:version, :integer, default: 1)
    field(:input, :map, default: %{})
    field(:state, :map, default: %{"phase" => "init"})
    field(:result, :map)
    field(:wait_policy, :string)
    field(:waiting_on_task_ids, :map, default: %{"ids" => []})
    field(:sleep_until, :utc_datetime_usec)
    field(:attempt, :integer, default: 0)
    field(:owner_node, :string)
    field(:lease, :string)
    field(:lease_expires_ms, :integer)
    field(:restart_limit, :integer, default: 5)
    field(:abandon_on_restart, :boolean, default: false)
    field(:abort_requested, :boolean, default: false)
    field(:background, :boolean, default: false)
    field(:created_seq, :integer)
    field(:updated_seq, :integer)

    timestamps(type: :utc_datetime_usec)
  end

  @all_statuses ~w(pending running waiting sleeping completing completed failed aborted cancelled orphaned)
  @terminal_statuses ~w(completed failed aborted cancelled orphaned)
  @unleased %{lease: nil, lease_expires_ms: nil}

  def terminal?(%__MODULE__{status: status}), do: status in @terminal_statuses

  @doc "The statuses that no transition leaves."
  @spec terminal_statuses() :: [String.t()]
  def terminal_statuses, do: @terminal_statuses

  def changeset(task, attrs) do
    task
    |> cast(attrs, [
      :conversation_id,
      :owner_task_id,
      :kind,
      :status,
      :phase,
      :version,
      :input,
      :state,
      :result,
      :wait_policy,
      :waiting_on_task_ids,
      :sleep_until,
      :attempt,
      :owner_node,
      :lease,
      :lease_expires_ms,
      :restart_limit,
      :abandon_on_restart,
      :abort_requested,
      :background,
      :created_seq,
      :updated_seq
    ])
    |> validate_required([:conversation_id, :kind, :status, :phase, :created_seq, :updated_seq])
    |> validate_inclusion(:status, @all_statuses)
    |> validate_number(:attempt, greater_than_or_equal_to: 0)
    |> validate_number(:restart_limit, greater_than_or_equal_to: 0)
  end

  # A settled task has no owner any more. Clearing the lease with the status keeps a finished
  # task from looking held until the lease runs out (`SuperPi.Durable.Invariants`). A machine
  # that still holds the old token is fenced at its next write to the task.
  def transition_changeset(task, _from, to, params) do
    params = if to in @terminal_statuses, do: Map.merge(params, @unleased), else: params
    changeset(task, params)
  end
end
