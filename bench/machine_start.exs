# Start and restart churn of conversation machines under Horde (finding R8, task T29).
#
#     SUPER_PI_AUTO_MIGRATE=true mix run bench/machine_start.exs
#
# Settings (environment): CONVERSATIONS (default 20) conversations, ROUNDS (default 30). In each
# round every conversation starts its machine (`Locator.ensure_started/3`), waits until it is idle,
# is killed, and waits until its name is gone, all conversations in parallel.
#
# Reports the latency of a start (p50, p95, max), and the latency of a probe call to the machine
# supervisor while the churn runs. A start that blocks the supervisor (the old `Process.sleep`
# retry loop) shows up in the probe's maximum.

alias SuperPi.Conversation.Locator
alias SuperPi.Durable.Storage

env_int = fn name, default -> String.to_integer(System.get_env(name) || "#{default}") end
conversations = env_int.("CONVERSATIONS", 20)
rounds = env_int.("ROUNDS", 30)

ids = for _ <- 1..conversations, do: Storage.create_conversation!().id
IO.puts("conversations=#{conversations} rounds=#{rounds}")

# Probe: a call to the supervisor, in a loop, while the churn runs.
parent = self()

probe =
  spawn(fn ->
    loop = fn loop, acc ->
      receive do
        :stop -> send(parent, {:probe, acc})
      after
        0 ->
          t0 = System.monotonic_time(:microsecond)
          Horde.DynamicSupervisor.count_children(SuperPi.MachineSupervisor)
          loop.(loop, [System.monotonic_time(:microsecond) - t0 | acc])
      end
    end

    loop.(loop, [])
  end)

one_round = fn id ->
  t0 = System.monotonic_time(:microsecond)
  {:ok, pid} = Locator.ensure_started(id, [extensions: []], restart: :temporary)
  started = System.monotonic_time(:microsecond) - t0
  {:idle, _} = :gen_statem.call(pid, :get_state)
  ref = Process.monitor(pid)
  Process.exit(pid, :kill)

  receive do
    {:DOWN, ^ref, :process, ^pid, _} -> :ok
  end

  :ok = Locator.await_gone(id)
  started
end

t0 = System.monotonic_time(:millisecond)

starts =
  for _ <- 1..rounds do
    ids
    |> Task.async_stream(one_round, max_concurrency: conversations, timeout: 60_000)
    |> Enum.map(fn {:ok, us} -> us end)
  end
  |> List.flatten()
  |> Enum.sort()

elapsed = System.monotonic_time(:millisecond) - t0
send(probe, :stop)

probes =
  receive do
    {:probe, acc} -> Enum.sort(acc)
  end

pct = fn list, p -> Enum.at(list, min(length(list) - 1, trunc(length(list) * p))) end
ms = fn us -> Float.round(us / 1000, 2) end

IO.puts("#{length(starts)} starts in #{elapsed} ms (#{Float.round(length(starts) * 1000 / elapsed, 1)}/s)")
IO.puts("start latency ms: p50 #{ms.(pct.(starts, 0.5))} p95 #{ms.(pct.(starts, 0.95))} max #{ms.(List.last(starts))}")
IO.puts("supervisor probe ms (#{length(probes)} calls): p50 #{ms.(pct.(probes, 0.5))} p95 #{ms.(pct.(probes, 0.95))} max #{ms.(List.last(probes))}")
