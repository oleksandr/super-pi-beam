defmodule SuperPi.TigerStyleSafetyTest do
  @moduledoc """
  Safety invariants for TigerStyle hardening:
  - Bounded timeouts instead of `:infinity` fallbacks.
  - Zero dynamic `String.to_atom/1` allocations on untrusted CLI or telemetry inputs.
  """

  use ExUnit.Case, async: false
  use ExUnitProperties

  alias SuperPi.CLI
  alias SuperPi.Telemetry
  alias SuperPi.Workers.SubagentWorker

  describe "SubagentWorker.timeout/1" do
    test "returns positive timeout with slack for valid positive timeout_ms" do
      job = %Oban.Job{args: %{"timeout_ms" => 5_000}}
      assert SubagentWorker.timeout(job) == 35_000
    end

    test "returns bounded default (never :infinity) when timeout_ms is missing or invalid" do
      for job <- [
            %Oban.Job{args: %{}},
            %Oban.Job{args: %{"timeout_ms" => nil}},
            %Oban.Job{args: %{"timeout_ms" => 0}},
            %Oban.Job{args: %{"timeout_ms" => -100}},
            %Oban.Job{args: %{"timeout_ms" => "5000"}},
            :not_a_job
          ] do
        timeout = SubagentWorker.timeout(job)
        assert is_integer(timeout) and timeout > 0
      end
    end

    property "always returns a positive integer (never :infinity) for arbitrary job args" do
      value_gen =
        one_of([
          integer(),
          string(:printable),
          boolean(),
          constant(nil),
          constant(:infinity)
        ])

      args_gen =
        one_of([
          map_of(string(:alphanumeric, min_length: 1, max_length: 12), value_gen, max_length: 6),
          map(value_gen, fn v -> %{"timeout_ms" => v} end)
        ])

      check all(args <- args_gen) do
        timeout = SubagentWorker.timeout(%Oban.Job{args: args})
        assert is_integer(timeout) and timeout > 0
      end
    end
  end

  describe "CLI short flag parsing" do
    test "parses known short aliases accurately" do
      assert {:run, %{continue: true}, []} = CLI.parse_args(["-c"])
      assert {:run, %{help: true}, []} = CLI.parse_args(["-h"])
      assert {:run, %{print: "hello"}, []} = CLI.parse_args(["-p", "hello"])
      assert {:run, %{harness: "code"}, []} = CLI.parse_args(["-H", "code"])
      assert {:run, %{prompt_interactive: "hi"}, []} = CLI.parse_args(["-i", "hi"])
    end

    property "never creates new atoms for arbitrary 1-byte or multi-byte -x tokens" do
      # Warm up CLI parsing and OptionParser before measuring atom counts.
      _ = CLI.parse_args(["-h"])

      token_gen =
        one_of([
          # Arbitrary 1-byte flags (e.g. -x, -Z, -9, control/symbol bytes)
          map(integer(1..127), fn byte -> "-" <> <<byte>> end),
          # Arbitrary multi-byte short-style flags
          map(string(:utf8, min_length: 1, max_length: 8), fn s -> "-" <> s end),
          # Arbitrary long-style flags
          map(string(:alphanumeric, min_length: 1, max_length: 12), fn s -> "--" <> s end)
        ])

      check all(tokens <- list_of(token_gen, min_length: 1, max_length: 6)) do
        before = :erlang.system_info(:atom_count)
        _ = CLI.parse_args(tokens)
        after_count = :erlang.system_info(:atom_count)

        assert after_count == before
      end
    end
  end

  describe "Telemetry usage extraction" do
    setup do
      test_pid = self()
      handler_id = {__MODULE__, make_ref()}

      :telemetry.attach(
        handler_id,
        [:super_pi, :llm, :stop],
        fn _event, measurements, metadata, _config ->
          send(test_pid, {:llm_telemetry, measurements, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)
      :ok
    end

    test "extracts string-keyed and atom-keyed usage counts safely" do
      Telemetry.llm_span("test-model", fn ->
        {:ok, %{"usage" => %{"input_tokens" => 42, "output_tokens" => 17}}}
      end)

      assert_receive {:llm_telemetry, %{input_tokens: 42, output_tokens: 17}, %{status: "ok"}}

      Telemetry.llm_span("test-model", fn ->
        {:ok, %{"usage" => %{input_tokens: 12, output_tokens: 34}}}
      end)

      assert_receive {:llm_telemetry, %{input_tokens: 12, output_tokens: 34}, %{status: "ok"}}

      Telemetry.llm_span("test-model", fn ->
        {:ok, %{usage: %{input_tokens: 5, output_tokens: 6}}}
      end)

      assert_receive {:llm_telemetry, %{input_tokens: 5, output_tokens: 6}, %{status: "ok"}}
    end

    test "defaults malformed or negative usage values to 0" do
      for message <- [
            %{"usage" => %{"input_tokens" => -5, "output_tokens" => "bad"}},
            %{"usage" => "not-a-map"},
            %{"usage" => nil},
            %{}
          ] do
        Telemetry.llm_span("test-model", fn -> {:ok, message} end)
        assert_receive {:llm_telemetry, %{input_tokens: 0, output_tokens: 0}, %{status: "ok"}}
      end
    end

    property "handles arbitrary usage maps without creating new atoms" do
      # Warm up telemetry span path before counting atoms.
      Telemetry.llm_span("test-model", fn -> {:ok, %{"usage" => %{}}} end)
      assert_receive {:llm_telemetry, _, _}

      key_gen =
        one_of([
          constant("input_tokens"),
          constant("output_tokens"),
          constant(:input_tokens),
          constant(:output_tokens),
          string(:alphanumeric, min_length: 1, max_length: 16)
        ])

      val_gen =
        one_of([
          integer(-10..100_000),
          string(:alphanumeric, max_length: 8),
          constant(nil)
        ])

      usage_gen = map(list_of({key_gen, val_gen}, max_length: 6), &Map.new/1)

      check all(usage <- usage_gen) do
        before = :erlang.system_info(:atom_count)

        Telemetry.llm_span("test-model", fn ->
          {:ok, %{"usage" => usage}}
        end)

        after_count = :erlang.system_info(:atom_count)
        assert after_count == before

        assert_receive {:llm_telemetry, %{input_tokens: in_tok, output_tokens: out_tok}, _meta}
        assert is_integer(in_tok) and in_tok >= 0
        assert is_integer(out_tok) and out_tok >= 0
      end
    end
  end
end
