# Write throughput of the durable store with many conversations (finding R2, task T19).
#
#     SUPER_PI_STORAGE_BACKEND=postgres DATABASE_URL=ecto://postgres:postgres@127.0.0.1:55477/super_pi_bench \
#       SUPER_PI_AUTO_MIGRATE=true POOL_SIZE=60 mix run bench/seq.exs
#
# Settings (environment): CONVERSATIONS (default 50), WRITES per conversation (default 200),
# DEFERRED=1 (default) stages a deferred `pi.live` document before every write, as a streaming
# machine does, DEFERRED=0 does not. IDLE_MS (default 5000) is the length of the idle phase.
#
# Phase 1 (idle): no writer runs. Counts the sequence numbers the app takes by itself, which is
# the cost of the periodic `DeferredFlusher` tick. Phase 2: every conversation does WRITES
# committed `Storage.append_entry!/3` calls in parallel. Reports commits/s and the latency of one
# write (p50, p95, max).

alias SuperPi.Durable.{DeferredFlusher, Storage}

env_int = fn name, default -> String.to_integer(System.get_env(name) || "#{default}") end

conversations = env_int.("CONVERSATIONS", 50)
writes = env_int.("WRITES", 200)
idle_ms = env_int.("IDLE_MS", 5_000)
deferred? = System.get_env("DEFERRED", "1") == "1"

backend = Application.get_env(:super_pi, :storage_backend, :sqlite)
IO.puts("backend=#{backend} conversations=#{conversations} writes=#{writes} deferred=#{deferred?}")

conv_ids = for _ <- 1..conversations, do: Storage.create_conversation!().id

# Phase 1: idle contention.
seq_before = Storage.current_seq()
Process.sleep(idle_ms)
idle_seqs = Storage.current_seq() - seq_before

IO.puts(
  "idle: #{idle_seqs} sequence numbers in #{idle_ms} ms (#{Float.round(idle_seqs * 1000 / idle_ms, 2)}/s)"
)

# Phase 2: concurrent writers.
seq_before = Storage.current_seq()
started = System.monotonic_time(:microsecond)

latencies =
  conv_ids
  |> Task.async_stream(
    fn id ->
      for i <- 1..writes do
        if deferred? do
          DeferredFlusher.stage_deferred("conversation", id, "pi.live", %{
            "status" => "streaming",
            "n" => i
          })
        end

        t0 = System.monotonic_time(:microsecond)
        Storage.append_entry!(id, "pi.message", %{"n" => i})
        System.monotonic_time(:microsecond) - t0
      end
    end,
    max_concurrency: conversations,
    timeout: :infinity,
    ordered: false
  )
  |> Enum.flat_map(fn {:ok, list} -> list end)
  |> Enum.sort()

elapsed_s = (System.monotonic_time(:microsecond) - started) / 1_000_000
total = length(latencies)
pct = fn p -> Enum.at(latencies, min(total - 1, ceil(total * p / 100) - 1)) / 1000 end

IO.puts("writes: #{total} in #{Float.round(elapsed_s, 2)} s")
IO.puts("commits/s: #{Float.round(total / elapsed_s, 1)}")

IO.puts(
  "latency ms: p50=#{Float.round(pct.(50), 2)} p95=#{Float.round(pct.(95), 2)} max=#{Float.round(List.last(latencies) / 1000, 2)}"
)

IO.puts("sequence numbers taken: #{Storage.current_seq() - seq_before} for #{total} writes")
