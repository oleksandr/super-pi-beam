defmodule SuperPi.Workers.InvariantWorker do
  @moduledoc """
  Oban worker in the `:invariants` queue. It runs `SuperPi.Durable.Invariants.check/0` and
  reports each violation. It repairs nothing.

  The check is off by default. Set `config :super_pi, :invariant_check, true` (or the environment
  variable `SUPER_PI_INVARIANT_CHECK=true`) and the application adds a cron entry that runs the
  worker every 10 minutes (`SuperPi.Application.oban_config/0`). The cron leader inserts one job
  for the whole cluster. A job can also be inserted by hand with `new(%{})`.

  Each violation emits `[:super_pi, :invariants, :violation]` with measurements `%{count: 1}`
  and the metadata `:kind`, `:conversation_id`, `:task_id` and `:message`. A run with violations
  also writes one warning to the log. A clean run writes nothing.

  `max_attempts: 1`: the next run repeats the check.
  """
  use Oban.Worker, queue: :invariants, max_attempts: 1

  require Logger

  alias SuperPi.Durable.Invariants

  @event [:super_pi, :invariants, :violation]

  @doc "The cron expression of the scheduled run: every 10 minutes."
  @spec cron() :: String.t()
  def cron, do: "*/10 * * * *"

  @impl Oban.Worker
  def timeout(_job), do: 120_000

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    case Invariants.check() do
      [] ->
        :ok

      violations ->
        Enum.each(violations, &:telemetry.execute(@event, %{count: 1}, &1))

        Logger.warning(
          "[Invariants] #{length(violations)} durable invariant violations:\n" <>
            Invariants.format(violations)
        )

        :ok
    end
  end
end
