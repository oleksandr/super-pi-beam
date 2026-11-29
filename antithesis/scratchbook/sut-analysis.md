---
sut_path: /Users/oleksandr.lobunetsphysicsx.ai/Work/oleksandr/super-pi-beam
commit: 2c09e9234ceec44bece831de657193f472512a5c
updated: 2026-11-04
external_references:
  - path: /Users/oleksandr.lobunetsphysicsx.ai/Documents/Main/05 - Projects/Pi-BEAM-Prototype
    why: Development history and specs (docs 10, 11, 24, 26, 27 and the Kanban board). Source of the claimed guarantees (REQ-DUR, REQ-FSM, REQ-CLU, REQ-WS, REQ-PG). Each claim is a lead to test, not a fact.
---

# SUT Analysis: Super-Pi-BEAM

Code was read from a `git archive` of commit `b8e5bde`. The 2026-11-04 catalog review checked the claims used by the catalog against `2c09e92`. Commits between them change the OpenAI provider (Responses API, auth command) and MCP tool declaration (`MCP.Manager.declare_tools/1`, scoped per conversation).

## Summary

Super-Pi-BEAM is a durable agent harness on the BEAM (Elixir 1.20, OTP 28). One `:gen_statem` per conversation runs the agent loop (LLM call, tool calls, compaction). All state is in a SQL database (SQLite on one node, PostgreSQL in a cluster). Interfaces: OpenAI-compatible HTTP gateway, JSON-RPC, MCP, ACP, AG-UI, CLI.

Antithesis fits best on three areas:

1. The durable core (global `seq`, task state machine, deferred ETS flush) under concurrent writers and database faults.
2. Recovery: machine restart, node loss, drain, Horde placement, resumed turns.
3. Cluster-wide uniqueness claims (one machine per conversation, exactly-once schedule fire, one conversation per gateway session).

Pure functions (permission decisions, cron math, web policy, memory ranking) already have `StreamData` property tests. They do not need Antithesis.

## Assumptions

- The cluster topology to test is the one in `deploy/docker-compose.yml`: N release nodes, one PostgreSQL, `dnspoll` discovery.
- LLM calls go to a scripted fake server through the OpenAI provider. A real model adds no value and costs state space.
- SQLite is out of scope. It runs on one node only (REQ-CLU-08), so it has no distributed behavior.

## Open Questions

- Resolved at `2c09e92`: `SUPER_PI_OPENAI_BASE_URL` in `config/runtime.exs` sets `openai_base_url`. Models in `:openai_responses_models` (default `gpt-6-astra`) call `/responses`, not `/chat/completions`.
- Does the tenant enable node termination, node hang, network partition and clock faults? Many P0 properties need them. `(needs human input)`

## 1. Architecture and data flow

```
client -> Gateway (Plug/Bandit, /v1/chat/completions, SSE) --+
client -> RPC (TCP/stdio JSON-RPC)                           +--> Locator.ensure_started(conv_id)
client -> MCP / ACP / AG-UI                                  |         |
                                                             |         v
                       Horde.Registry {:conversation_machine, id}  (one pid per conversation, cluster-wide)
                                                                       |
                                       Conversation.Machine (:gen_statem)
   states: recovering -> idle -> preparing_request -> streaming_llm -> executing_tools
           -> settling_run -> idle;  also sleeping_backoff, awaiting_children, compacting
                    |                         |                       |
          Durable.TaskEngine           AI.Providers.*          SandboxRunner (tool task)
          (Fsmx in Ecto txs)           (LLM over HTTP)         -> Env.Local/Shared/Workspace
                    |
          Durable.Storage.commit/1 -> global seq row -> entries, documents, document_revisions, tasks
                    |
          Repo (Ecto) -> SQLite | PostgreSQL        Oban (generation_retry, compaction, subagents, schedule_*)
```

Key modules:

| Module | Role |
|---|---|
| `Conversation.Machine` (`machine.ex`, 1729 lines) | Turn coordinator. Holds runtime state in memory; durable state in tasks and entries. |
| `Conversation.Locator` | Finds or starts the machine through `Horde.DynamicSupervisor`. Retries 50 times on `:process_not_registered_via`. |
| `Durable.TaskEngine` | Task FSM. Row locks (`FOR UPDATE`) on PostgreSQL. `reconcile_on_open!/1` is the recovery routine. |
| `Durable.Storage` | `commit/1`: allocate `seq`, drain deferred ETS updates, run the caller's function in one transaction. |
| `Durable.Doc`, `DocCache` | Rewindable documents (`pi.agent`, `pi.usage`, `pi.live`, `pi.inbox`, `pi.provider`). Per-node ETS cache with PubSub invalidation and 5 s TTL. |
| `Durable.DeferredFlusher` | Stages streaming deltas in ETS, flushes every 1 s. |
| `Gateway.Sessions` | Table `gateway_sessions`, unique `(principal, session_id)`. |
| `Schedule`, `Workers.Schedule*` | Cron and webhook runs. Oban unique job on `[:schedule_id, :fire_at]` plus a conditional claim. |
| `Drain` | SIGTERM handling: stop accepting, wait for busy machines (30 s), stop. |
| `Plugins.Permissions`, `Env.Workspace` | Policy and capability layers for tools. |
| `Plugins.Subagent`, `Workers.SubagentWorker` | Non-blocking delegation using `waiting` tasks and a child machine. |

## 2. State management and persistence

Tables: `conversations`, `entries` (unique `(conversation_id, seq)`), `tasks`, `submissions` (unique `(conversation_id, request_id)`; no code writes it), `documents`, `document_revisions` (unique `(document_id, seq)`), `record_ids` (row `global_seq`), `gateway_sessions`, `schedules`, `memories`, `artifacts`, Oban tables.

- **Global `seq`.** `next_seq!/0` runs `INSERT ... ON CONFLICT DO UPDATE ... RETURNING` on one row. The row lock lasts until commit. Every writing transaction is therefore serialized, and `seq` order should equal commit order. Every transaction takes the seq row first, then task rows, so lock order is fixed.
- **Task states.** `pending`, `running`, `waiting`, `sleeping`, `completing`, then terminal `completed`, `failed`, `aborted`, `cancelled`, `orphaned`. `start_task/1` locks the row and returns `:already_running` for a second claimer. Tasks record `owner_node`.
- **In-memory only.** Machine struct (pending tool calls, steer messages, active LLM task), the staged ETS deltas (`:super_pi_deferred_pending`), the doc cache, `UI.Broker` ETS tables, `FileLock` processes, `Drain` flag (`persistent_term`).
- **Non-atomic user submit.** The idle `submit` handler calls `append_entry!` (user message), then `create_task`, then `start_task`. These are three transactions (`machine.ex:437-480`).
- **Deferred commit.** `Storage.commit/1` reads the pending ETS table before it opens the transaction, drains each item under its own `seq`, and deletes the item from ETS only if the value is unchanged.

## 3. Concurrency model

- One machine process per conversation. The LLM call and each tool run in a separate monitored task. The machine handles `cancel`, `steer`, `get_state` during them.
- Many processes write the same database: machines, the flusher, Oban workers, gateway request processes, RPC connections.
- Cross-node: Horde registry and supervisor (eventually consistent), `Phoenix.PubSub` (default `:pg`), `Oban` with PostgreSQL, `pg_advisory_xact_lock` for shared-workspace file edits.
- Documented limit (`locator.ex`): a netsplit can briefly allow two machines for one conversation. Horde removes one after the nodes reconnect. Task rows carry the owner node so the survivor "does not reset a live task".

## 4. Claimed guarantees (to test, not to trust)

| Claim | Source |
|---|---|
| A transition is in memory only after the durable commit. A rejected transition leaves state unchanged. | REQ-FSM-01, -02 (doc 10) |
| A crashed machine restarts in `:recovering`, resets `running` tasks, bumps `attempt`; `attempt > 5` fails the task. | REQ-FSM-03..05 |
| At most one machine per conversation in the cluster. | REQ-CLU-02 |
| A machine restarts on a live node and resumes the pending task when its node stops. | REQ-CLU-03 |
| Recovery resets only tasks whose owner node is not live. | REQ-CLU-04 |
| After a commit every node drops cached copies with an older seq. | REQ-CLU-05 |
| SIGTERM: stop accepting, finish or hand off turns, stop. | REQ-CLU-07 |
| Tool call and result are never separated; every call has a result before the next user entry. | REQ-PBT-06; `machine.ex:1516` comment |
| A schedule fire runs once even with two peers up and survives the owner node dying. | doc 27 "Verification" |
| `submit` with `request_id` is idempotent. | doc 10 §6.2 |
| Gateway session mapping survives restart and is shared by nodes; a race creates one conversation. | REQ-PG-05; `sessions.ex` moduledoc |
| A remote caller cannot raise its permission mode above the ceiling. | `permissions.ex` `clamp_mode` |

## 5. Failure-prone areas

1. **Recovery coverage is partial.** `reconcile_on_open!` handles `running`, `waiting`, `completing`. It ignores `sleeping`. `GenerationWakeWorker` moves a `sleeping` task to `pending` and does not tell the machine. Only a machine start or a `resume_pending` cast (called only by `schedule.ex`) picks up a `pending` turn (`resume_or_idle`). A machine that restarted while its task slept, then idles, may never resume that task. Suspected from code reading; unvalidated.
2. **Horde restart is not reliable.** The cluster test comments say survivors sometimes drop the child and start nothing until the next request calls `ensure_started`. REQ-CLU-03 says the system SHALL restart the machine.
3. **Live-node test uses `Node.list/0`.** `owned_by_other_live_node?/1` treats a node outside `Node.list()` as dead. Under a partition both sides think the other is dead, so each can reset and re-run the other's task.
4. **Submit is three transactions.** A crash between them leaves a user entry without a task, or a pending task that is not resumed until the next machine start.
5. **Staged ETS deltas are volatile.** Up to 1 s of `pi.live` deltas is lost on node kill by design (REQ-DUR-04). The pinned overlay never expires on its node.
6. **Doc cache is best effort.** PubSub invalidation plus 5 s TTL. A partitioned node can serve a stale value up to the TTL, and `:pinned` entries never expire.
7. **Shared workspace lock holds a database transaction** (up to 120 s) around file I/O. A database fault during the critical section is untested.
8. **Idempotent submit appears unimplemented.** `submissions` has a unique index but no module reads or writes it, and `rpc/server.ex` does not use `request_id`. Unvalidated.
9. **Test suite shape.** About 59 000 lines of Elixir. Unit and integration tests run on SQLite. `make test-postgres` and `make test-cluster` exist. Cluster tests use three `:peer` nodes with a fixed kill (`:erlang.halt`) and no network faults, no hangs, no clock faults.

## 6. Recent history that matters

Docs 20, 21, 24 and 26 list defects that were fixed later (PostgreSQL migration order, row locks on tasks, seq collision between drain and commit, Horde wiring, gateway session table, owner-node lease). The current code has fixes for all of these. Each fix is a regression target: the fix may not cover every interleaving.

## 7. Existing test tooling worth reusing

- `test/support/faults.ex`: scripted responders, tool executors, raising extensions.
- `test/support/cluster_support.ex`: three-peer helper.
- Fake MCP servers (`fake_mcp_server.exs`, `fake_http_mcp_server.ex`): reuse as a call-counting tool server.
