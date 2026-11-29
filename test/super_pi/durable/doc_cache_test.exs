defmodule SuperPi.Durable.DocCacheTest do
  # The membership fake and the document cache are global.
  use ExUnit.Case, async: false

  alias SuperPi.Durable.{Doc, DocCache}
  alias SuperPi.Testing.Membership, as: FakeMembership

  @topic "super_pi:doc_cache"
  @cache :super_pi_doc_cache

  setup do
    Doc.ensure_ets!()
    Phoenix.PubSub.subscribe(SuperPi.PubSub, @topic)
    :ok
  end

  # Runs `broadcast/1` in another process: `broadcast_from` skips the caller, and the test
  # process listens on the topic.
  defp broadcast_from_peer(keys) do
    Task.async(fn -> DocCache.broadcast(keys) end) |> Task.await(5_000)
  end

  describe "broadcast/1" do
    test "does nothing without other nodes" do
      FakeMembership.install!([])
      assert :ok = broadcast_from_peer([{"conversation", 1, "pi.agent", ""}])
      refute_receive {:doc_invalidate, _, _}, 50
    end

    test "tells the other nodes which keys changed, each key once" do
      FakeMembership.install!([:peer@host])
      key = {"conversation", 1, "pi.agent", ""}
      other = {"conversation", 2, "pi.agent", ""}

      assert :ok = broadcast_from_peer([key, other, key])

      assert_receive {:doc_invalidate, origin, keys}, 1_000
      assert origin == node()
      assert keys == [key, other]
    end

    test "an empty key list sends nothing even with other nodes" do
      FakeMembership.install!([:peer@host])
      assert :ok = broadcast_from_peer([])
      refute_receive {:doc_invalidate, _, _}, 50
    end

    test "the broadcasting process does not receive its own message" do
      FakeMembership.install!([:peer@host])
      assert :ok = DocCache.broadcast([{"conversation", 1, "pi.agent", ""}])
      refute_receive {:doc_invalidate, _, _}, 50
    end
  end

  describe "invalidation from another node" do
    test "drops the cache entries that the other node wrote" do
      stale = {"conversation", 987_654, "pi.test", ""}
      kept = {"conversation", 987_655, "pi.test", ""}
      :ets.insert(@cache, {stale, %{"v" => 1}, 1, :pinned})
      :ets.insert(@cache, {kept, %{"v" => 2}, 1, :pinned})
      on_exit(fn -> :ets.delete(@cache, kept) end)

      send(Process.whereis(DocCache), {:doc_invalidate, :peer@host, [stale]})
      # The process answers a call only after it has handled the earlier message.
      :sys.get_state(DocCache)

      assert :ets.lookup(@cache, stale) == []
      assert [{^kept, _, _, _}] = :ets.lookup(@cache, kept)
    end

    test "ignores a message that this node sent" do
      key = {"conversation", 987_656, "pi.test", ""}
      :ets.insert(@cache, {key, %{"v" => 1}, 1, :pinned})
      on_exit(fn -> :ets.delete(@cache, key) end)

      send(Process.whereis(DocCache), {:doc_invalidate, node(), [key]})
      :sys.get_state(DocCache)

      assert [{^key, _, _, _}] = :ets.lookup(@cache, key)
    end

    test "survives a message it does not know" do
      pid = Process.whereis(DocCache)
      send(pid, :unexpected)
      :sys.get_state(DocCache)
      assert Process.whereis(DocCache) == pid
      assert Process.alive?(pid)
    end
  end
end
