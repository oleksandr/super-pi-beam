defmodule SuperPi.Event.ReplayPropertyTest do
  use ExUnit.Case, async: false
  use ExUnitProperties

  alias SuperPi.Clock
  alias SuperPi.Event.Replay

  @events :super_pi_event_replay
  @heads :super_pi_event_replay_heads

  defp new_conv, do: 50_000_000 + System.unique_integer([:positive])

  defp cleanup_conv(conv_id) do
    :ets.match_delete(@events, {{conv_id, :_}, :_})
    :ets.delete(@heads, conv_id)
  end

  defp event_count_for(conv_id) do
    :ets.select_count(@events, [{{{conv_id, :_}, :_}, [], [true]}])
  end

  defp with_app_env(key, value, fun) do
    prev = Application.fetch_env(:super_pi, key)
    Application.put_env(:super_pi, key, value)

    try do
      fun.()
    after
      case prev do
        {:ok, old} -> Application.put_env(:super_pi, key, old)
        :error -> Application.delete_env(:super_pi, key)
      end
    end
  end

  property "record/2 is strictly monotonic and ring size never exceeds :event_replay_size" do
    check all(
            ring_size <- integer(1..32),
            count <- integer(1..80)
          ) do
      conv = new_conv()

      try do
        with_app_env(:event_replay_size, ring_size, fn ->
          positions = for n <- 1..count, do: Replay.record(conv, %{"n" => n})

          assert positions == Enum.to_list(1..count)
          assert Replay.head(conv) == count
          assert event_count_for(conv) == min(count, ring_size)
        end)
      after
        cleanup_conv(conv)
      end
    end
  end

  property "since/2 returns exact ordered suffix with accurate gap flag" do
    check all(
            ring_size <- integer(1..32),
            count <- integer(0..64),
            after_pos <- integer(0..80)
          ) do
      conv = new_conv()

      try do
        with_app_env(:event_replay_size, ring_size, fn ->
          if count > 0 do
            for n <- 1..count, do: Replay.record(conv, %{"n" => n})
          end

          %{events: events, gap: gap} = Replay.since(conv, after_pos)

          oldest_kept = if count == 0, do: 1, else: max(1, count - ring_size + 1)
          start_pos = max(after_pos + 1, oldest_kept)

          expected_positions =
            if count > 0 and start_pos <= count,
              do: Enum.to_list(start_pos..count),
              else: []

          expected_gap =
            after_pos > count or (count > 0 and oldest_kept > after_pos + 1)

          assert Enum.map(events, &elem(&1, 0)) == expected_positions
          assert Enum.map(events, &elem(&1, 1)) == Enum.map(expected_positions, &%{"n" => &1})
          assert gap == expected_gap
        end)
      after
        cleanup_conv(conv)
      end
    end
  end

  property "sweep removes only expired entries and preserves live entries" do
    check all(
            expired_count <- integer(1..6),
            live_count <- integer(1..6)
          ) do
      expired_convs = for _ <- 1..expired_count, do: new_conv()
      live_convs = for _ <- 1..live_count, do: new_conv()
      ttl_ms = 60_000
      now = Clock.monotonic_ms()

      try do
        with_app_env(:event_replay_ttl_ms, ttl_ms, fn ->
          for conv <- expired_convs do
            assert Replay.record(conv, %{"state" => "expired"}) == 1
            :ets.update_element(@heads, conv, {3, now - ttl_ms - 10_000})
          end

          for conv <- live_convs do
            assert Replay.record(conv, %{"state" => "live"}) == 1
            :ets.update_element(@heads, conv, {3, now + 60_000})
          end

          send(Replay, :sweep)
          _ = :sys.get_state(Replay)

          for conv <- expired_convs do
            assert Replay.head(conv) == 0
            assert event_count_for(conv) == 0
            assert Replay.since(conv, 0) == %{events: [], gap: false}
          end

          for conv <- live_convs do
            assert Replay.head(conv) == 1
            assert event_count_for(conv) == 1
            assert Replay.since(conv, 0) == %{events: [{1, %{"state" => "live"}}], gap: false}
          end
        end)
      after
        Enum.each(expired_convs ++ live_convs, &cleanup_conv/1)
      end
    end
  end

  test "enforces :event_replay_conversations_max cap by evicting oldest conversations" do
    :ets.delete_all_objects(@events)
    :ets.delete_all_objects(@heads)

    cap = 5
    convs = for _ <- 1..12, do: new_conv()
    base_time = Clock.monotonic_ms()

    try do
      with_app_env(:event_replay_conversations_max, cap, fn ->
        for {conv, idx} <- Enum.with_index(convs, 1) do
          assert Replay.record(conv, %{"idx" => idx}) == 1
          :ets.update_element(@heads, conv, {3, base_time + idx * 10})
          assert :ets.info(@heads, :size) <= cap
        end

        assert :ets.info(@heads, :size) == cap

        # The newest `cap` conversations remain; older ones were evicted.
        {evicted, kept} = Enum.split(convs, length(convs) - cap)

        for conv <- evicted do
          assert Replay.head(conv) == 0
          assert event_count_for(conv) == 0
        end

        for conv <- kept do
          assert Replay.head(conv) == 1
        end
      end)
    after
      Enum.each(convs, &cleanup_conv/1)
    end
  end
end
