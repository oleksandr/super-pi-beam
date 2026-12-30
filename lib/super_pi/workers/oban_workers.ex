defmodule SuperPi.Workers.GenerationWakeWorker do
  @moduledoc """
  Oban worker in `:generation_retry` queue that wakes sleeping `GenerationTask` records
  when their rate-limit backoff deadline (`sleep_until`) expires (`REQ-OBAN-01`).

  The wake sets the task to `pending`. The worker then makes sure that a machine runs for the
  conversation and tells it to resume (`Machine.resume_pending/1`). Without that, a turn whose
  machine died while it slept would stay pending until an unrelated request started a machine.
  A machine that still sleeps on the same task resumes by itself, and ignores the message.

  A job that finds the task already `pending` only repeats the machine start. That is the retry
  after a start that failed once.
  """
  use Oban.Worker, queue: :generation_retry, max_attempts: 5

  require Logger

  alias SuperPi.Conversation.{Locator, Machine}
  alias SuperPi.Durable.{Doc, TaskEngine}
  alias SuperPi.Harness

  @impl Oban.Worker
  def timeout(_job), do: 60_000

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"task_id" => task_id} = args}) do
    task = SuperPi.Repo.get(SuperPi.Durable.Schemas.Task, task_id)
    job_wake_at = Map.get(args, "wake_at")

    cond do
      is_nil(task) ->
        :ok

      task.status == "pending" ->
        resume_machine(task)

      task.status != "sleeping" ->
        :ok

      is_binary(job_wake_at) and is_struct(task.sleep_until, DateTime) and
          DateTime.to_iso8601(task.sleep_until) != job_wake_at ->
        :ok

      true ->
        case TaskEngine.wake_sleeping_task(task_id) do
          {:ok, task} -> resume_machine(task)
          {:error, :not_sleeping} -> :ok
          {:error, reason} -> {:error, reason}
        end
    end
  end

  # The machine starts with the extensions of the harness that the conversation names, as a
  # remote caller would get them. A running machine keeps its own.
  defp resume_machine(task) do
    case Locator.ensure_started(task.conversation_id,
           extensions: extensions(task.conversation_id)
         ) do
      {:ok, pid} ->
        Machine.resume_pending(pid)
        :ok

      {:error, reason} ->
        Logger.warning(
          "[GenerationWakeWorker] no machine for conversation #{task.conversation_id}: #{inspect(reason)}"
        )

        {:error, reason}
    end
  end

  defp extensions(conversation_id) do
    agent = Doc.snapshot("conversation", conversation_id, "pi.agent") || %{}

    harness =
      case Harness.fetch(agent["harness"] || Harness.default().id()) do
        {:ok, mod} -> mod
        _ -> Harness.default()
      end

    Harness.remote_extensions(harness)
  end
end

defmodule SuperPi.Workers.CompactionWorker do
  @moduledoc """
  Oban worker in `:compaction` queue that runs background (`backgroundTokens`) and threshold
  context compaction tasks (`REQ-OBAN-02`).
  """
  use Oban.Worker,
    queue: :compaction,
    max_attempts: 3,
    unique: [period: 60, keys: [:conversation_id]]

  @impl Oban.Worker
  def timeout(_job), do: 180_000

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"conversation_id" => conv_id} = args}) do
    opts =
      case Map.get(args, "keep_recent_tokens") do
        k when is_integer(k) -> [keep_recent_tokens: k]
        _ -> []
      end

    _ = SuperPi.Compaction.compact!(conv_id, :background, opts)

    Phoenix.PubSub.broadcast(
      SuperPi.PubSub,
      "conversation:#{conv_id}",
      {:compaction_job_triggered, args}
    )

    :ok
  end
end

defmodule SuperPi.Workers.VerificationWorker do
  @moduledoc """
  Oban worker in `:verification` queue for `after_run` (`runEndTask`) verification jobs.
  """
  use Oban.Worker, queue: :verification, max_attempts: 2

  @impl Oban.Worker
  def timeout(_job), do: 60_000

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"task_id" => task_id, "conversation_id" => conv_id}}) do
    Phoenix.PubSub.broadcast(
      SuperPi.PubSub,
      "conversation:#{conv_id}",
      {:verification_job_triggered, task_id}
    )

    :ok
  end
end

defmodule SuperPi.Workers.SubagentWorker do
  @moduledoc """
  Oban worker in the `:subagents` queue: runs one child conversation for `delegate_subagent`.

  The plugin creates the child conversation and its `pi.subagent` task, then enqueues this job. Any
  node can run it, so the queue limit (`config :super_pi, Oban, queues: [subagents: n]`) bounds the
  children of the whole cluster. The job:

  1. claims the task (`pending` to `running`). A task that was aborted while it waited is skipped.
  2. starts the child's machine and submits the prompt. The machine is unique in the cluster, so
     it may run on another node than this job.
  3. settles the task with the final text (`complete_task/2`) or the error (`fail_task/2`). That
     wakes the parent, whose machine is parked in `:awaiting_children`.

  `max_attempts: 1`: an LLM turn can have side effects (a worker edits files), so a retry could
  repeat them. A job lost with its node is not retried. The child's machine is restarted by Horde,
  resumes the turn from the durable state and settles the task itself (`settle/2`, called from
  the machine when the turn of a child conversation ends). If only the machine is lost, this job
  starts it again and waits for the task to settle.

  Test hook: `config :super_pi, :subagent_machine_opts` is merged into the child machine's
  options (an `llm_responder`, say). A job argument cannot carry a function.
  """
  use Oban.Worker, queue: :subagents, max_attempts: 1

  alias SuperPi.Clock
  alias SuperPi.Conversation.{Locator, Machine}
  alias SuperPi.Durable.Schemas.Task, as: TaskSchema
  alias SuperPi.Durable.TaskEngine
  alias SuperPi.Event
  alias SuperPi.Plugins.Subagent

  require Logger

  @max_summary_chars 8_000
  @poll_ms 200
  @default_timeout_ms_max 600_000
  @default_kill_slack_ms 30_000

  # Oban kills a job that outlives the child's own deadline by this much (`:subagent_kill_slack_ms`).
  @impl Oban.Worker
  def timeout(%Oban.Job{args: %{"timeout_ms" => ms}}) when is_integer(ms) and ms > 0,
    do: ms + SuperPi.Config.get(:subagent_kill_slack_ms, @default_kill_slack_ms)

  def timeout(_job) do
    SuperPi.Config.get(:subagent_default_timeout_ms, @default_timeout_ms_max) +
      SuperPi.Config.get(:subagent_kill_slack_ms, @default_kill_slack_ms)
  end

  @impl Oban.Worker
  def perform(%Oban.Job{
        args: %{"task_id" => task_id, "child_conversation_id" => child_id} = args
      }) do
    case retrying(fn -> TaskEngine.start_task(task_id) end) do
      {:ok, task} ->
        run(task, child_id, args)

      {:error, reason} ->
        # Aborted before it started, or claimed twice.
        Logger.info("[SubagentWorker] task #{task_id} not started: #{inspect(reason)}")
    end

    :ok
  end

  defp run(task, child_id, %{"role" => role, "prompt" => prompt, "timeout_ms" => timeout_ms}) do
    Event.publish(
      Event.subagent_started(task.conversation_id, task.owner_task_id, child_id, role, prompt)
    )

    outcome =
      try do
        run_turn(task, child_id, role, prompt, timeout_ms)
      rescue
        e -> {:error, "subagent crashed: #{Exception.message(e)}"}
      catch
        :exit, reason -> {:error, "subagent exited: #{inspect(reason)}"}
      end

    case outcome do
      :settled -> :ok
      {:timeout, message} -> settle_and_stop(task.id, child_id, {:error, message}, true)
      outcome -> settle_and_stop(task.id, child_id, outcome, false)
    end
  end

  defp run_turn(task, child_id, role, prompt, timeout_ms) do
    deadline = now() + timeout_ms
    opts = machine_opts(role)
    turn = %{task_id: task.id, child_id: child_id, prompt: prompt, opts: opts, deadline: deadline}

    with {:ok, pid} <- start_machine(child_id, opts) do
      # A parent that was cancelled between the claim and now has aborted this task.
      if aborted?(task.id), do: {:error, "aborted"}, else: submit_turn(pid, turn, timeout_ms)
    end
  end

  # The submit carries a request id, so sending it again is safe: a machine that stored the first
  # one runs no second turn.
  defp submit_turn(pid, turn, timeout_ms) do
    submit_opts = [timeout: max(turn.deadline - now(), 1), request_id: request_id(turn.task_id)]

    case Machine.safe_submit(pid, turn.prompt, submit_opts) do
      {:ok, msg} ->
        {:ok, final_text(msg)}

      {:error, {:timeout, {:gen_statem, :call, _}}} ->
        {:timeout, "timed out after #{timeout_ms} ms"}

      # The machine is gone (its node stopped, or it crashed). Horde or the supervisor restarts it.
      {:error, {_reason, {:gen_statem, :call, _}}} ->
        take_over(turn, timeout_ms)

      {:error, reason} ->
        {:error, format_reason(reason)}
    end
  end

  defp request_id(task_id), do: "subagent-task-#{task_id}"

  # Make sure a machine runs, then send the prompt again. A restarted machine resumes a stored
  # turn by itself and settles the task, and the repeated submit waits for that turn. A machine that
  # died before it stored the prompt has nothing to resume: only the repeated submit starts the turn.
  # The check runs on every poll: right after a node loss the registry may still hold the dead
  # machine (so the first check finds a pid that is gone), and Horde does not always restart the
  # machine itself.
  defp take_over(turn, timeout_ms) do
    cond do
      settled?(turn.task_id) ->
        :settled

      now() > turn.deadline ->
        {:timeout, "timed out after #{timeout_ms} ms"}

      true ->
        Process.sleep(@poll_ms)

        case keep_machine(turn.child_id, turn.opts) do
          {:ok, pid} -> submit_turn(pid, turn, timeout_ms)
          _ -> take_over(turn, timeout_ms)
        end
    end
  end

  # The job never retries (`max_attempts: 1`), and the parent waits for the task until it settles.
  # A brief database error (a lost transaction, a deadlock) in the claim or the settle must not
  # leave the task open, so each is tried again, a few times.
  defp retrying(fun, attempts \\ 3) do
    fun.()
  rescue
    e ->
      if attempts > 1 do
        Logger.warning("[SubagentWorker] retrying after: #{Exception.message(e)}")
        Process.sleep(@poll_ms)
        retrying(fun, attempts - 1)
      else
        reraise e, __STACKTRACE__
      end
  end

  defp start_machine(child_id, opts) do
    case Locator.ensure_started(child_id, opts) do
      {:ok, pid} -> {:ok, pid}
      {:error, reason} -> {:error, "could not start the subagent: #{inspect(reason)}"}
    end
  end

  # A failed or timed out start is retried on the next poll, until the deadline.
  defp keep_machine(child_id, opts) do
    Locator.ensure_started(child_id, opts)
  catch
    :exit, _ -> :error
  end

  # The outcome is recorded before the machine is cancelled: the machine's own settle of a cancelled
  # turn must not win and hide the reason.
  defp settle_and_stop(task_id, child_id, outcome, cancel?) do
    retrying(fn -> settle(task_id, outcome) end)

    case Locator.whereis(child_id) do
      pid when is_pid(pid) ->
        if cancel?, do: Machine.cancel(pid)
        stop_machine(pid, child_id)

      nil ->
        :ok
    end
  end

  defp stop_machine(pid, child_id) do
    try do
      :gen_statem.stop(pid, :normal, 5_000)
    catch
      :exit, _ -> :ok
    end

    Locator.await_gone(child_id)
    :ok
  end

  @doc """
  Records how the child ended on its `pi.subagent` task, once. Called by this worker and by the
  child's machine when its turn ends, whichever comes first; the later call changes nothing. The
  event `subagent_finished` is published by the call that settles the task.
  """
  @spec settle(integer(), {:ok, String.t()} | {:error, term()}) :: :ok
  def settle(task_id, outcome) do
    with %TaskSchema{} = task <- TaskEngine.get_task(task_id),
         false <- TaskSchema.terminal?(task),
         {:ok, %TaskSchema{} = running} <- ensure_running(task) do
      settled =
        case outcome do
          {:ok, text} -> TaskEngine.complete_task(running.id, %{"summary" => truncate(text)})
          {:error, reason} -> TaskEngine.fail_task(running.id, format_reason(reason))
        end

      with {:ok, %TaskSchema{} = done} <- settled, do: publish_finished(done)
    end

    :ok
  end

  defp ensure_running(%TaskSchema{status: "pending", id: id}), do: TaskEngine.start_task(id)
  defp ensure_running(task), do: {:ok, task}

  defp publish_finished(%TaskSchema{} = task) do
    result = task.result || %{}

    Event.publish(
      Event.subagent_finished(
        task.conversation_id,
        task.owner_task_id,
        task.input["child_conversation_id"],
        task.status,
        result["summary"] || result["error"]
      )
    )
  end

  @doc "Machine options of a child with this role: its extensions, plus the test hook."
  @spec machine_opts(String.t()) :: keyword()
  def machine_opts(role),
    do:
      [extensions: Subagent.child_extensions(role)] ++
        SuperPi.Config.get(:subagent_machine_opts, [])

  @doc "The text of an assistant message."
  @spec final_text(term()) :: String.t()
  def final_text(%{"content" => blocks}) when is_list(blocks) do
    blocks
    |> Enum.map(&Map.get(&1, "text"))
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n")
    |> String.trim()
  end

  def final_text(_), do: ""

  defp format_reason(:cancelled), do: "cancelled"
  defp format_reason(reason), do: SuperPi.AI.Provider.format_error(reason)

  defp truncate(text) when is_binary(text) and byte_size(text) > @max_summary_chars do
    safe_utf8_prefix(binary_part(text, 0, @max_summary_chars)) <> "\n[truncated]"
  end

  defp truncate(text), do: text

  # Trim up to 3 trailing bytes if `binary_part/3` sliced inside a multi-byte UTF-8 codepoint.
  defp safe_utf8_prefix(bin) when byte_size(bin) == 0, do: ""

  defp safe_utf8_prefix(bin) do
    if String.valid?(bin) do
      bin
    else
      safe_utf8_prefix(binary_part(bin, 0, byte_size(bin) - 1))
    end
  end

  defp aborted?(task_id),
    do: match?(%TaskSchema{abort_requested: true}, TaskEngine.get_task(task_id))

  defp settled?(task_id) do
    case TaskEngine.get_task(task_id) do
      %TaskSchema{} = task -> TaskSchema.terminal?(task)
      nil -> true
    end
  end

  defp now, do: Clock.monotonic_ms()
end
