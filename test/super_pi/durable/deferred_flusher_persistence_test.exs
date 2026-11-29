defmodule SuperPi.Durable.DeferredFlusherPersistenceTest do
  use SuperPi.DataCase, async: false

  alias SuperPi.Durable.DeferredFlusher
  alias SuperPi.Durable.Doc
  alias SuperPi.Durable.Storage

  import ExUnit.CaptureLog

  @usage_scope {"conversation", "pi.usage"}

  defp stage_usage(conv, input_tokens) do
    {scope_kind, kind} = @usage_scope

    DeferredFlusher.stage_deferred(scope_kind, conv.id, kind, %{
      "inputTokens" => input_tokens,
      "outputTokens" => 0,
      "costUsd" => 0.0
    })
  end

  describe "persistence of staged deferred data" do
    test "flush_now! keeps staged data when the DB write fails" do
      conv = Storage.create_conversation!()

      # A tuple cannot be JSON-encoded, so the DB write must fail.
      DeferredFlusher.stage_deferred("conversation", conv.id, "pi.live", %{"bad" => {:not, :json}})

      assert DeferredFlusher.pending_count() == 1

      raised? =
        try do
          DeferredFlusher.flush_now!()
          false
        rescue
          _ -> true
        end

      assert raised?, "precondition: flush_now! must fail on a non-encodable value"

      assert DeferredFlusher.pending_count() == 1,
             "staged data was deleted from ETS although the DB write failed"
    end

    test "a rolled-back commit does not discard staged deferred data" do
      conv = Storage.create_conversation!()
      stage_usage(conv, 7)
      assert DeferredFlusher.pending_count() == 1

      assert_raise RuntimeError, "boom", fn ->
        Storage.commit(fn _seq -> raise "boom" end)
      end

      assert DeferredFlusher.pending_count() == 1,
             "commit drained the pending table, then rolled back; the staged data is lost"
    end

    test "staged data is flushed when the flusher is shut down" do
      conv = Storage.create_conversation!()

      # Take over from the application's flusher so a periodic tick cannot flush first.
      :ok = Supervisor.terminate_child(SuperPi.Supervisor, DeferredFlusher)
      Process.flag(:trap_exit, true)

      try do
        {:ok, pid} = DeferredFlusher.start_link(flush_interval_ms: 600_000)
        ref = Process.monitor(pid)

        stage_usage(conv, 42)

        # This is what a supervisor does on shutdown.
        Process.exit(pid, :shutdown)
        assert_receive {:DOWN, ^ref, :process, ^pid, _}, 5_000

        # Drop caches so the read comes from the database.
        :ets.delete_all_objects(:super_pi_doc_cache)
        :ets.delete_all_objects(:super_pi_deferred_pending)

        assert %{"inputTokens" => 42} = Doc.snapshot("conversation", conv.id, "pi.usage"),
               "up to one flush interval of staged state is lost on shutdown (no trap_exit / terminate/2)"
      after
        Supervisor.restart_child(SuperPi.Supervisor, DeferredFlusher)
      end
    end
  end

  describe "periodic flush logging and staging" do
    test "a failing periodic flush is logged, not silently swallowed" do
      conv = Storage.create_conversation!()

      DeferredFlusher.stage_deferred("conversation", conv.id, "pi.live", %{"bad" => {:not, :json}})

      log =
        capture_log(fn ->
          send(Process.whereis(DeferredFlusher), :flush_tick)
          :sys.get_state(DeferredFlusher)
        end)

      assert log =~ "flush",
             "periodic flush failed (staged value is not JSON) but nothing was logged"
    end

    test "stage_deferred does not query the database" do
      parent = self()
      id = "stage-deferred-query-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        id,
        [:super_pi, :repo, :sq_lite, :query],
        fn _event, _m, meta, _cfg -> send(parent, {:repo_query, meta[:query]}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(id) end)

      DeferredFlusher.stage_deferred("conversation", 1, "pi.live", %{"a" => 1})

      refute_received {:repo_query, _},
                      "stage_deferred hits the DB on every call (Storage.current_seq)"
    end
  end
end
