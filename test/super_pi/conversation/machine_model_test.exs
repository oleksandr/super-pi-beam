defmodule SuperPi.Conversation.MachineModelTest do
  @moduledoc """
  A stateful test of the conversation machine (T21, R16).

  The property generates command lists (submit, cancel, compact, model steps, tool results, kills,
  clock moves, child settlements), runs them against a real machine and compares the machine with
  the naive model of `SuperPi.TestSupport.MachineModel` after each command. See that module for
  what the model tracks and what it leaves out.

  A failure prints the shrunk command list and the seed. Repeat it with `mix test --seed <seed>`.
  """
  use SuperPi.DataCase, async: false
  use ExUnitProperties

  # The durable invariants also hold when the test ends.
  @moduletag :invariants

  alias SuperPi.TestSupport.MachineModel, as: MM

  @max_runs 200
  @max_commands 40

  setup do
    {:ok, _clock} = SuperPi.Testing.Clock.start(utc: ~U[2026-01-01 00:00:00Z])
    :ok
  end

  # --- Generators ---

  defp step_gen do
    # A batch has up to two ledger calls, and `:spawn` only as the last call. An empty batch
    # becomes one ledger call.
    tools =
      gen all(
            ledgers <- integer(0..2),
            spawn? <- boolean()
          ) do
        specs = List.duplicate(:ledger, ledgers) ++ if(spawn?, do: [:spawn], else: [])
        {:tools, if(specs == [], do: [:ledger], else: specs)}
      end

    frequency([
      {6, constant(:text)},
      {4, tools},
      {1, constant(:error)},
      {1, map(integer(1..3), &{:retry, &1})},
      {1, constant({:retry, :long})}
    ])
  end

  defp command_gen do
    frequency([
      {5, map(member_of([:queue, :queue, :steer, :write]), &{:submit, &1})},
      {1, constant(:cancel)},
      {1, constant(:compact)},
      {9, map(step_gen(), &{:llm_step, &1})},
      {5, constant(:tool_result)},
      {1, constant(:kill_machine)},
      {2, map(member_of([10, 1_000, 30_000, 120_000]), &{:advance_clock, &1})},
      {2, constant(:child_settles)}
    ])
  end

  defp commands_gen, do: list_of(command_gen(), max_length: @max_commands)

  # --- The property ---

  @tag timeout: 120_000
  property "random command lists keep the machine and the model in step" do
    {:ok, coverage} = Agent.start_link(fn -> %{} end)
    seed = ExUnit.configuration()[:seed]

    try do
      check all(commands <- commands_gen(), max_runs: @max_runs, max_shrinking_steps: 1000) do
        result = MM.run(commands)

        Agent.update(coverage, fn acc ->
          acc = Map.update(acc, :commands, result.commands, &(&1 + result.commands))
          acc = Map.update(acc, :kills, result.kills, &(&1 + result.kills))

          Enum.reduce(result.states, acc, fn state, acc ->
            Map.update(acc, state, 1, &(&1 + 1))
          end)
        end)
      end
    rescue
      e ->
        IO.puts("\nMachineModelTest failed. Seed: #{seed} (mix test --seed #{seed})")
        reraise e, __STACKTRACE__
    end

    reached = Agent.get(coverage, & &1)

    for state <- ["compacting", "recovering", "settling_run"] do
      assert Map.get(reached, state, 0) >= 1,
             "no run reached #{state}; states reached: #{inspect(reached)}"
    end
  end

  # --- The model itself ---

  describe "the reference model" do
    test "a text step ends the turn and settles the submit" do
      m = run_model([{:submit, :queue}, {:llm_step, :text}])
      assert MM.state_class(m) == :idle
      assert m.settled == %{1 => :ok_turn}
    end

    test "a queued submit starts a turn when the first one ends" do
      m = run_model([{:submit, :queue}, {:submit, :queue}, {:llm_step, :text}])
      assert MM.state_class(m) == :busy
      assert m.settled == %{1 => :ok_turn}
    end

    test "a steer makes the next response start another request" do
      m = run_model([{:submit, :queue}, {:submit, :steer}, {:llm_step, :text}])
      assert MM.state_class(m) == :busy
      assert m.settled == %{2 => :steered}
    end

    test "a kill settles the callers and keeps the turn" do
      m = run_model([{:submit, :queue}, {:submit, :queue}, :kill_machine])
      assert MM.state_class(m) == :busy
      assert m.settled == %{1 => :exit, 2 => :exit}
    end
  end

  # --- Directed sequences ---
  #
  # Cases that the random lists reach only rarely. Each one runs against a real machine, with the
  # same checks as the property.

  describe "directed sequences" do
    test "the retry cap ends the turn after three retries" do
      MM.run([{:submit, :queue}] ++ List.duplicate({:llm_step, {:retry, 1}}, 4))
    end

    test "a kill counts the lost model request as a retry" do
      MM.run([
        {:submit, :queue},
        {:llm_step, {:retry, 1}},
        {:llm_step, {:retry, 1}},
        :kill_machine,
        {:llm_step, {:retry, 1}}
      ])
    end

    test "the model call deadline ends a turn that waits too long, on the virtual clock" do
      MM.run([{:submit, :queue}] ++ List.duplicate({:advance_clock, 120_000}, 5))
    end

    test "a steer while a tool runs skips the rest of the batch" do
      MM.run([
        {:submit, :queue},
        {:llm_step, {:tools, [:ledger, :ledger, :spawn]}},
        {:submit, :steer},
        :tool_result,
        {:llm_step, :text}
      ])
    end

    test "a queued submit and a compaction wait behind a cancelled turn's successor" do
      MM.run([
        {:submit, :queue},
        {:submit, :queue},
        :compact,
        :cancel,
        {:llm_step, :text},
        {:submit, :steer}
      ])
    end

    test "a parked turn answers compact, cancel and a kill" do
      MM.run([
        {:submit, :queue},
        {:llm_step, {:tools, [:spawn]}},
        :compact,
        {:submit, :steer},
        :kill_machine,
        :child_settles,
        {:llm_step, :text}
      ])
    end

    test "a steer wakes a turn that sleeps in a long backoff" do
      MM.run([
        {:submit, :queue},
        {:llm_step, {:retry, :long}},
        {:submit, :steer},
        {:llm_step, :text}
      ])
    end

    test "a machine that restarts after the due time resumes a sleeping turn" do
      MM.run([
        {:submit, :queue},
        {:llm_step, {:retry, :long}},
        {:advance_clock, 120_000},
        :kill_machine,
        {:llm_step, :text}
      ])
    end

    test "a kill after a tool took effect does not apply the key again" do
      MM.run([
        {:submit, :queue},
        {:llm_step, {:tools, [:ledger]}},
        :kill_machine,
        {:llm_step, :text}
      ])
    end
  end

  # --- Defects that the model found ---
  #
  # The shrunk command lists of R24, R25 and R26 (T21). The property would find each one again, but
  # rarely, so each one has a directed test.

  describe "defects that the model found" do
    # `Machine.cancel/1` recorded a "Tool call cancelled" result in the history but published no
    # `tool_completed` event, so a client that follows the events saw an open tool call.
    test "a cancel while a tool runs still ends the tool call in the event stream" do
      MM.run([{:submit, :queue}, {:llm_step, {:tools, [:ledger]}}, :cancel])
    end

    # The `:write` clause of the machine appended in every state. During a tool run the user entry
    # landed between the assistant tool call and its result. Each manual compaction then moved its
    # cut one entry on, the third one cut at the write and kept the result without its call.
    test "a write while a tool runs does not split the call from its result" do
      MM.run([
        {:submit, :queue},
        {:llm_step, {:tools, [:ledger]}},
        :compact,
        :compact,
        {:submit, :write},
        :compact
      ])
    end

    # `resume_or_idle/1` left a sleeping turn whose wake time is ahead to its Oban job, and the
    # new machine armed no timer (7.11 of the plan). In tests the job never runs, so the turn waited.
    test "a machine that restarts while its turn sleeps in a backoff resumes the turn" do
      MM.run([{:submit, :queue}, {:llm_step, {:retry, :long}}, :kill_machine])
    end

    test "a machine that restarts while its turn sleeps keeps the turn asleep until its wake time" do
      MM.run([
        {:submit, :queue},
        {:llm_step, {:retry, :long}},
        {:advance_clock, 30_000},
        :kill_machine,
        {:advance_clock, 30_000},
        :kill_machine,
        {:llm_step, :text}
      ])
    end
  end

  defp run_model(commands) do
    Enum.reduce(commands, MM.new(), fn command, m ->
      {m, concrete} = MM.concretize(m, command)
      MM.apply_command(m, concrete)
    end)
  end
end
