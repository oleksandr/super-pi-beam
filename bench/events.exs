# Event fan-out with a slow subscriber, and the cost of publishing (finding R9, task T29).
#
#     SUPER_PI_AUTO_MIGRATE=true mix run bench/events.exs
#
# Settings (environment): EVENTS (default 200000) text deltas of BYTES (default 100) bytes each.
#
# "before" is the old path: the consumer subscribes to the PubSub topic itself, and a message goes
# to its mailbox whether it reads or not (`Phoenix.PubSub.broadcast/3`, what `Event.publish/1`
# did). "after" is `Event.subscribe/2`: the consumer gets events through a bounded buffer.
#
# Phase 1: a consumer that never reads. Reports its mailbox length and the memory of the consumer
# and of the buffering process after EVENTS deltas. Phase 2: the time of one publish with no
# subscriber, and with one subscriber that keeps up.

alias SuperPi.Event

events = String.to_integer(System.get_env("EVENTS") || "200000")
bytes = String.to_integer(System.get_env("BYTES") || "100")
chunk = String.duplicate("x", bytes)

mb = fn b -> Float.round(b / 1_048_576, 2) end

# A consumer that holds its mailbox without reading (a client that does not drain its socket).
stuck = fn subscribe, conv ->
  parent = self()

  pid =
    spawn(fn ->
      subscribe.(conv)
      send(parent, {:ready, self(), Process.get({:event_subscription, conv})})

      receive do
        :release -> :ok
      end
    end)

  receive do
    {:ready, ^pid, sub} -> {pid, sub}
  end
end

phase1 = fn label, subscribe, publish, conv ->
  {consumer, sub} = stuck.(subscribe, conv)
  t0 = System.monotonic_time(:millisecond)
  for _ <- 1..events, do: publish.(conv, chunk)
  elapsed = System.monotonic_time(:millisecond) - t0
  if sub, do: GenServer.call(sub, :stats)
  :erlang.garbage_collect(consumer)
  if sub, do: :erlang.garbage_collect(sub)
  {:message_queue_len, queued} = Process.info(consumer, :message_queue_len)
  {:memory, consumer_mem} = Process.info(consumer, :memory)
  sub_mem = if sub, do: elem(Process.info(sub, :memory), 1), else: 0

  IO.puts(
    "#{label}: mailbox #{queued} messages, consumer #{mb.(consumer_mem)} MB, " <>
      "buffer process #{mb.(sub_mem)} MB, #{events} publishes in #{elapsed} ms"
  )

  send(consumer, :release)
end

IO.puts("events=#{events} bytes=#{bytes}")

phase1.(
  "before (PubSub subscribe)",
  fn conv -> Phoenix.PubSub.subscribe(SuperPi.PubSub, Event.topic(conv)) end,
  fn conv, text ->
    Phoenix.PubSub.broadcast(
      SuperPi.PubSub,
      Event.topic(conv),
      {:conversation_event, conv, Event.to_wire(Event.text_delta(conv, 1, 0, text))}
    )
  end,
  9_000_001
)

phase1.(
  "after  (Event.subscribe) ",
  fn conv -> Event.subscribe(conv) end,
  fn conv, text -> Event.publish(Event.text_delta(conv, 1, 0, text)) end,
  9_000_002
)

# Phase 2: the cost of one publish.
time_us = fn fun ->
  n = 100_000
  t0 = System.monotonic_time(:microsecond)
  for _ <- 1..n, do: fun.()
  Float.round((System.monotonic_time(:microsecond) - t0) / n, 2)
end

old_publish = fn conv ->
  fn ->
    Phoenix.PubSub.broadcast(
      SuperPi.PubSub,
      Event.topic(conv),
      {:conversation_event, conv, Event.to_wire(Event.text_delta(conv, 1, 0, chunk))}
    )
  end
end

new_publish = fn conv -> fn -> Event.publish(Event.text_delta(conv, 1, 0, chunk)) end end

IO.puts("publish, no subscriber: before #{time_us.(old_publish.(9_000_003))} us, after #{time_us.(new_publish.(9_000_004))} us")

drain = fn conv ->
  spawn(fn ->
    Event.subscribe(conv)
    loop = fn loop -> receive do _ -> loop.(loop) end end
    loop.(loop)
  end)
end

drain.(9_000_006)
spawn(fn ->
  Phoenix.PubSub.subscribe(SuperPi.PubSub, Event.topic(9_000_005))
  loop = fn loop -> receive do _ -> loop.(loop) end end
  loop.(loop)
end)

Process.sleep(200)

IO.puts("publish, one reading subscriber: before #{time_us.(old_publish.(9_000_005))} us, after #{time_us.(new_publish.(9_000_006))} us")
