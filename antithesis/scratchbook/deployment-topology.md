---
sut_path: /Users/oleksandr.lobunetsphysicsx.ai/Work/oleksandr/super-pi-beam
commit: 2c09e9234ceec44bece831de657193f472512a5c
updated: 2026-11-04
external_references:
  - path: /Users/oleksandr.lobunetsphysicsx.ai/Documents/Main/05 - Projects/Pi-BEAM-Prototype
    why: Doc 26 (cluster and workspace model) and doc 04 give the production topology. `deploy/docker-compose.yml` in the repo is the base.
---

# Deployment Topology

## Summary

Four container types: three SUT nodes, one PostgreSQL, one fake LLM server, one workload client. Nodes must be separate containers because Antithesis injects faults per container. All three nodes run the same release image from the repo `Dockerfile`.

```
                    +-------------------------+
                    | workload (client)       |
                    | test template, SDK      |
                    +---+---------+-------+---+
          HTTP /v1/...  |         | SQL   | HTTP (control, call counts)
                        v         v       v
 +------------+   +------------+  +---------------+     +---------------+
 | super-pi-1 |<->| super-pi-2 |  | postgres      |     | fake-llm      |
 +-----+------+   +-----+------+  +-------+-------+     | (scripted     |
       |                |                 ^             |  OpenAI API)  |
       +-----<->--------+---<->super-pi-3-+             +-------^-------+
        Erlang distribution (epmd 4369, 9100-9155)              |
        all nodes -> postgres (Ecto, Oban LISTEN/NOTIFY)        |
        all nodes -> fake-llm (HTTP) ---------------------------+
```

## Containers

| Container | Image source | Role | Runs | Connects to | Replicas |
|---|---|---|---|---|---|
| `super-pi-1..3` | Existing `Dockerfile` (release `bin/super_pi start`) | Service (SUT) | Gateway on 4000, Horde, Oban, Ecto | each other (distribution), `postgres`, `fake-llm` | 3 |
| `postgres` | Official `postgres:18` | Dependency | Durable store, Oban queue | all nodes, workload | 1 |
| `fake-llm` | New small Dockerfile (workload language) | Dependency (test double) | Scripted OpenAI chat-completions server | all nodes | 1 |
| `workload` | New Dockerfile with test template at `/opt/antithesis/test/v1/main/` | Client | Test commands, SDK assertions | gateway of each node, `postgres`, `fake-llm` control port | 1 |

A one-shot `migrate` container (as in `deploy/docker-compose.yml`) runs `SuperPi.Release.migrate()` before the nodes start. It must exit before `setup_complete`.

## Why each choice

- **Three nodes, not two.** Horde and the Oban cron leader need a quorum-like majority to show interesting failures. Two nodes cannot show "the survivors disagree". Doc 26 and `cluster_test.exs` already use three.
- **PostgreSQL, not SQLite.** SQLite is single-node only (REQ-CLU-08). All P0 cluster properties need PostgreSQL.
- **One PostgreSQL, not a replica set.** The SUT treats it as a single dependency. A replica adds state space with no SUT logic to test. PostgreSQL itself is a fault target (network, hang, kill) because the SUT's reaction is under test. Durability of PostgreSQL itself is out of scope; keep `fsync=on`.
- **Fake LLM instead of a real model.** The workload scripts tool calls, slow streams, HTTP 429 (to reach `sleeping_backoff`), malformed JSON and mid-stream disconnects. The mock provider (`mock_llm: true`) only echoes and cannot emit tool calls. The fake server also counts tool-visible side effects.
- **No Redis, no S3, no MCP container in the first pass.** The artifact store uses PostgreSQL. A call-counting MCP server for the "tool executes at most once" property can run inside the `fake-llm` container later.
- **Shared-workspace volume deferred.** `shared-file-lock-excludes-concurrent-edits` (P2) needs one extra volume mounted on all nodes. Add it only when that property is implemented.
- **No web or scheduler harness in the first pass** except for `scheduled-fire-at-most-once` and `scheduled-fire-eventually-runs`, which needs only the gateway tool surface and the `schedule_*` tools.

## SUT configuration for Antithesis

- `SUPER_PI_STORAGE_BACKEND=postgres`, `DATABASE_URL=ecto://...@postgres:5432/super_pi`.
- `SUPER_PI_CLUSTER_STRATEGY=dnspoll` (or `epmd` with static hosts: simpler and deterministic; prefer `epmd` here).
- `SUPER_PI_GATEWAY=true`, `SUPER_PI_GATEWAY_BIND=0.0.0.0`, `SUPER_PI_GATEWAY_TOKEN=<fixed>`.
- `SUPER_PI_OPENAI_BASE_URL=http://fake-llm:PORT/v1` points the OpenAI provider at the fake LLM. Use a Chat Completions model name; models in `:openai_responses_models` (default `gpt-6-astra`) call `/responses`, which the fake LLM would also need to serve.
- Shorten timers so interesting states occur inside a run: `await_poll_ms`, `deferred_flush_interval_ms`, `drain_timeout_ms`, `doc_cache_ttl_ms`. Keep production ratios (for example TTL 5 s, flush 1 s) unless a property needs otherwise.
- `restart_limit` default stays 5.

## SDK selection

- Workload: pick one language with an Antithesis SDK. Python is the lowest-effort choice for HTTP and SQL clients. Go is the choice if the team prefers static binaries.
- SUT: no Elixir SDK exists. Workload-only assertions first. SUT-side hooks (see `existing-assertions.md`) for P0 properties that need internal state: `one-turn-runner-per-conversation`, `permission-gate-never-bypassed`, `tool-call-executes-at-most-once`.
- Coverage instrumentation: not available for the BEAM. Search guidance comes from `Sometimes`/`Reachable` assertions in the workload.

## Faults required

| Fault | Needed by | Note |
|---|---|---|
| Node termination (kill) of `super-pi-*` | P0 recovery properties, `restart-limit-terminates-crash-loop` | Usually disabled by default. Confirm with the tenant owner. |
| Node termination of `postgres` | `acked-commits-survive-crash`, deferred flush properties | Restart must keep the data volume. |
| Network partition and bad node | `one-turn-runner-per-conversation`, `doc-staleness-bounded-across-nodes`, `agent-doc-tools-no-lost-update` | Partition between `super-pi-*` containers but not to `postgres` is the interesting case. Antithesis partitions containers into groups, so include `postgres` in one group in some runs. |
| Node hang / CPU throttle | `restart-limit-terminates-crash-loop`, `orphaned-turn-resumes-after-node-loss` (hung owner), `db-hang-does-not-wedge-node` (hang of `postgres`), tool timeouts | |
| Clock jitter | `scheduled-fire-at-most-once`, `scheduled-fire-eventually-runs` | Disabled by default in many tenants. Affects all containers equally. |
| Graceful stop (SIGTERM) | `drain-keeps-accepted-turns` | Node termination "graceful" mode. |

Liveness checks use `eventually_` commands (faults paused) or `ANTITHESIS_STOP_FAULTS` for mid-run checks.

## Test template layout (for `antithesis-workload`)

- `first_`: create schedules and conversations, seed the fake LLM script.
- `parallel_driver_submit_turns`: many concurrent turns through different nodes (non-stream and SSE), with request tagging.
- `parallel_driver_delegate`: turns that delegate to subagents.
- `serial_driver_schedule`: creates short-period schedules and records expected fires.
- `anytime_db_invariants`: SQL checks that hold at any moment (seq order, task FSM, pairing of stored tool results).
- `eventually_quiescence`: after faults stop, checks that stuck tasks, waiting parents and pending turns are gone.
- `finally_`: acked-turn audit (every acked reply has its stored entry).

## Open Questions

- Which faults does the tenant enable? `(needs human input)`
- Can PostgreSQL run with a persistent volume that survives container kill in the Antithesis environment? `(needs human input)`
