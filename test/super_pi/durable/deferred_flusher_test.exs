defmodule SuperPi.Durable.DeferredFlusherTest do
  @moduledoc """
  The periodic flush and the per-conversation drain of deferred documents (finding R2, task T19).

  Each test replaces the supervised flusher by one that the test owns, so the virtual clock
  (`SuperPi.Testing.Clock`) drives its ticks.
  """
  use SuperPi.DataCase, async: false

  alias SuperPi.Durable.{DeferredFlusher, Doc, Storage}
  alias SuperPi.Testing.Clock

  @pending :super_pi_deferred_pending

  setup do
    {:ok, _clock} = Clock.start()
    :ok = Supervisor.terminate_child(SuperPi.Supervisor, DeferredFlusher)
    :ets.delete_all_objects(@pending)
    {:ok, pid} = DeferredFlusher.start_link(flush_interval_ms: 1_000)

    on_exit(fn ->
      # The flusher is linked to the test process, so it is already shutting down.
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, _}, 5_000
      Supervisor.restart_child(SuperPi.Supervisor, DeferredFlusher)
    end)

    :ok
  end

  # One flusher tick: advance the virtual clock past the interval, then wait until the flusher
  # has handled the message.
  defp tick do
    Clock.advance(1_000)
    :sys.get_state(DeferredFlusher)
    :ok
  end

  defp stage(conv, status) do
    DeferredFlusher.stage_deferred("conversation", conv.id, "pi.live", %{"status" => status})
  end

  defp stored(conv), do: Doc.snapshot_for_update("conversation", conv.id, "pi.live")
  defp pending?(conv), do: :ets.member(@pending, {"conversation", conv.id, "pi.live", ""})

  describe "an idle flusher" do
    test "takes no sequence number on a tick" do
      before = Storage.current_seq()

      for _ <- 1..5, do: tick()

      assert Storage.current_seq() == before
    end

    test "still flushes when a document is pending (the idle test is not vacuous)" do
      conv = Storage.create_conversation!()
      stage(conv, "streaming")
      before = Storage.current_seq()

      tick()

      assert Storage.current_seq() > before
      assert DeferredFlusher.pending_count() == 0
      assert %{"status" => "streaming"} = stored(conv)

      # Nothing pending any more: the next tick is idle again.
      settled = Storage.current_seq()
      tick()
      assert Storage.current_seq() == settled
    end
  end

  describe "a commit of one conversation" do
    test "does not flush the pending documents of another conversation" do
      a = Storage.create_conversation!()
      b = Storage.create_conversation!()
      stage(a, "streaming-a")
      stage(b, "streaming-b")

      Storage.append_entry!(a.id, "pi.message", %{"n" => 1})

      refute pending?(a)
      assert pending?(b)
      assert %{"status" => "streaming-a"} = stored(a)
      assert %{"status" => "idle"} = stored(b)
    end

    test "the next flusher tick persists the documents of the other conversation" do
      a = Storage.create_conversation!()
      b = Storage.create_conversation!()
      stage(a, "streaming-a")
      stage(b, "streaming-b")
      Storage.append_entry!(a.id, "pi.message", %{"n" => 1})
      assert %{"status" => "idle"} = stored(b)

      tick()

      refute pending?(b)
      assert %{"status" => "streaming-b"} = stored(b)
    end

    test "the documents of the other conversation survive the death of its writer" do
      a = Storage.create_conversation!()
      b = Storage.create_conversation!()

      # A stand-in for the machine of B: it stages a document and dies at once.
      {pid, ref} = spawn_monitor(fn -> stage(b, "streaming-b") end)
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}

      Storage.append_entry!(a.id, "pi.message", %{"n" => 1})
      assert pending?(b)

      tick()

      assert %{"status" => "streaming-b"} = stored(b)
    end

    test "the documents of the other conversation are flushed when the flusher stops" do
      a = Storage.create_conversation!()
      b = Storage.create_conversation!()
      stage(b, "streaming-b")
      Storage.append_entry!(a.id, "pi.message", %{"n" => 1})
      assert pending?(b)

      pid = Process.whereis(DeferredFlusher)
      Process.flag(:trap_exit, true)
      GenServer.stop(pid, :shutdown)

      assert %{"status" => "streaming-b"} = stored(b)
    end

    test "a commit without a conversation still flushes every pending document" do
      b = Storage.create_conversation!()
      stage(b, "streaming-b")

      Storage.commit(fn _seq -> :ok end)

      refute pending?(b)
      assert %{"status" => "streaming-b"} = stored(b)
    end
  end
end
