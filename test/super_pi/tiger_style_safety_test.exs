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

  describe "ProtectedPaths symlink hardening (P0-2)" do
    @tag :tmp_dir
    test "fails closed on symlink cycle without infinite recursion", %{tmp_dir: tmp_dir} do
      link_a = Path.join(tmp_dir, "cycle_a")
      link_b = Path.join(tmp_dir, "cycle_b")
      File.ln_s!(link_b, link_a)
      File.ln_s!(link_a, link_b)

      assert SuperPi.Plugins.ProtectedPaths.is_protected?(link_a)
    end

    @tag :tmp_dir
    test "blocks access through a symlinked parent directory pointing to .git", %{
      tmp_dir: tmp_dir
    } do
      git_dir = Path.join(tmp_dir, ".git")
      File.mkdir_p!(git_dir)
      File.write!(Path.join(git_dir, "config"), "secret")

      alias_dir = Path.join(tmp_dir, "safe_alias")
      File.ln_s!(git_dir, alias_dir)

      assert SuperPi.Plugins.ProtectedPaths.is_protected?(Path.join(alias_dir, "config"))
    end
  end

  describe "CommandRunner.Default output_bytes_max (P0-8)" do
    test "aborts and returns :output_limit_exceeded when command output exceeds cap" do
      res =
        SuperPi.CommandRunner.Default.run(
          ["sh", "-c", "printf '0123456789abcdef0123456789abcdef'"],
          timeout: 5_000,
          output_bytes_max: 16
        )

      assert res == {:error, :output_limit_exceeded}
    end
  end

  describe "StreamNormalizer bounded buffers (P0-7)" do
    test "emits :stream_limit_exceeded when line buffer exceeds cap" do
      prev = Application.get_env(:super_pi, :stream_normalizer_buffer_bytes_max)
      Application.put_env(:super_pi, :stream_normalizer_buffer_bytes_max, 32)

      on_exit(fn ->
        if prev == nil,
          do: Application.delete_env(:super_pi, :stream_normalizer_buffer_bytes_max),
          else: Application.put_env(:super_pi, :stream_normalizer_buffer_bytes_max, prev)
      end)

      st = SuperPi.AI.StreamNormalizer.new(:anthropic, "claude-sonnet-4-5")
      {events, next_st} = SuperPi.AI.StreamNormalizer.feed_chunk(st, String.duplicate("x", 64))

      assert [{:error, %{reason: :stream_limit_exceeded, retryable: false}}] = events
      assert next_st.limit_exceeded? == true
    end
  end

  describe "MCP.HTTPPlug batch size limit (P0-11)" do
    test "rejects JSON-RPC batch exceeding 100 items" do
      batch = for i <- 1..101, do: %{"jsonrpc" => "2.0", "id" => i, "method" => "ping"}

      conn =
        Plug.Test.conn(:post, "/", JSON.encode!(batch))
        |> Plug.Conn.put_req_header("content-type", "application/json")
        |> SuperPi.MCP.HTTPPlug.call(SuperPi.MCP.HTTPPlug.init([]))

      assert conn.status == 400
    end
  end

  describe "MCP.Transport.Stdio bounded :noeol line buffer (P0-9)" do
    test "closes transport with :line_too_long when :noeol chunks exceed max" do
      prev = Application.get_env(:super_pi, :mcp_stdio_line_bytes_max)
      Application.put_env(:super_pi, :mcp_stdio_line_bytes_max, 1024)

      on_exit(fn ->
        if prev == nil,
          do: Application.delete_env(:super_pi, :mcp_stdio_line_bytes_max),
          else: Application.put_env(:super_pi, :mcp_stdio_line_bytes_max, prev)
      end)

      {:ok, state} = SuperPi.MCP.Transport.Stdio.start(command: "cat")
      chunk = String.duplicate("a", 600)

      assert {:ignore, state} =
               SuperPi.MCP.Transport.Stdio.handle_info(
                 state,
                 {state.port, {:data, {:noeol, chunk}}}
               )

      assert {:closed, :line_too_long, _state} =
               SuperPi.MCP.Transport.Stdio.handle_info(
                 state,
                 {state.port, {:data, {:noeol, chunk}}}
               )
    end
  end
end
