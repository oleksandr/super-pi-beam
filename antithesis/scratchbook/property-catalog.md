---
sut_path: /Users/oleksandr.lobunetsphysicsx.ai/Work/oleksandr/super-pi-beam
commit: 2c09e9234ceec44bece831de657193f472512a5c
updated: 2026-11-04
external_references:
  - path: /Users/oleksandr.lobunetsphysicsx.ai/Documents/Main/05 - Projects/Pi-BEAM-Prototype
    why: Development history and specs. Source of claimed guarantees. Each guarantee is a property to test, not a verified fact.
---

# Property Catalog

## Summary

28 properties in 7 categories. 7 are P0 (most critical), 16 are P1, 5 are P2. Evidence per property is in `properties/{slug}.md`.

Priority rule: a property is P0 when its violation corrupts durable state, loses or duplicates agent work with side effects, or leaves a turn stuck, and Antithesis faults (kill, partition, hang, clock) are needed to reach it.

Existing `StreamData` suites already cover pure logic (permission decisions, cron math, web policy, memory ranking, context derivation, FSM transition matrix, stream parsing). The catalog does not repeat them. It targets what they cannot reach: concurrency, recovery, and cluster behavior under faults.

Assertion types in the catalog:

| Type | Count | Where used |
|---|---|---|
| `Always` | 39 | 28 properties. A property with more than one check names each check (for example `one-turn-runner-per-conversation` has three); each named check gets its own assertion message. Liveness at quiescence uses `Always` inside `eventually_` commands (faults paused) |
| `Sometimes(cond)` | 16 | Proof that the hard path happened (recovery after kill, partition during turn, fire across leader change) |
| `Reachable` / `Unreachable` | 0 | None planned. No coverage instrumentation exists for the BEAM, so add `Sometimes` anchors first |

Most properties need only the workload (SQL reads, HTTP calls, the fake LLM's view of requests). Three need SUT-side hooks, which need a fallback-API wrapper because no Elixir SDK exists (see `existing-assertions.md`). Two (`seq-commit-order-visible`, `task-fsm-terminal-absorbing`) use a test-only PostgreSQL trigger that writes an audit row per commit, so the check sees every change instead of sampled snapshots. The trigger lives in the workload's database setup, not in the SUT.

Fault requirements are listed in `deployment-topology.md`. Several properties need node termination, partition and clock faults, which many tenants disable.

## Assumptions

- Topology: three release nodes, one PostgreSQL, a scripted fake LLM, one workload client.
- The workload can read PostgreSQL directly and can call the gateway on every node.
- The fake LLM sees every provider request. Provider requests carry no conversation id, so the workload plants a tag in each conversation's prompt and the fake LLM reads it (see `one-turn-runner-per-conversation`).
- The SUT points the OpenAI provider at the fake LLM with `SUPER_PI_OPENAI_BASE_URL` (`config/runtime.exs`). The workload uses a model name that the provider sends to `/chat/completions`, not one in `:openai_responses_models` (default `gpt-6-astra`, which uses `/responses`).
- The Quiet period for `eventually_` checks is long enough for Horde, Oban and `await_poll_ms` timers to settle (60 s virtual time as a starting point).

## Open Questions (catalog-wide)

- Which fault types does the tenant enable (kill, partition, hang, clock)? `(needs human input)`
- Is the fallback API usable from Elixir without a NIF? `(partial: exists per SDK index; wire format not read)`
- Rolling update with two release versions in one cluster is not covered. `drain-keeps-accepted-turns` covers SIGTERM only. In scope for the prototype?

---

## Category A: Durable data integrity

Concerns the `seq` clock, committed entries and documents under concurrent writers and database faults. If this fails, replay, watchers, forks and context derivation fail with it.

### seq-commit-order-visible — Sequence order equals commit order

| | |
|---|---|
| **Priority** | P1 |
| **Type** | Safety |
| **Property** | No transaction commits a `seq` lower than a `seq` that is already visible, and no `seq` value is used twice across `entries` and `document_revisions`. |
| **Invariant** | Two `Always` checks in an `anytime_` command. (1) `seq-commit-order`: a test-only `AFTER INSERT` trigger on `entries` and `document_revisions` writes `(seq, txid_current(), clock_timestamp())` to an audit table; the check asserts that, ordered by commit, `seq` never decreases. A poll of `WHERE seq > cursor` cannot detect the defect, because a late row with a lower `seq` never matches the query. (2) `seq-globally-unique`: no `seq` value appears in both tables or twice in one. The per-conversation unique index already enforces part of this. `Always` fits because one violation is a bug at any time. |
| **Antithesis Angle** | Many writers (machines, flusher, Oban, gateway) run in parallel. A node pause or a database hang between `next_seq!` and commit is where an out-of-order commit would appear if the row lock did not hold until commit. Every `next_seq!` call is inside a transaction (`Storage.commit/1`, `TaskEngine.tx/1`), so with one PostgreSQL the row lock should serialize all writers. The property is a cheap regression guard, not a likely failure. |
| **Why It Matters** | Watchers, ack-clocked RPC streams, forks (`snapshot_as_of`) and recovery all assume that `seq` order is commit order. A gap that fills later causes silent event loss. |

**Open Questions:**

- Does the deferred-drain `seq` (allocated before the caller's `seq`) ever commit in a different order than allocated? Both are in one transaction, so both should be visible together. Not tested under faults.
- Can the audit trigger record true commit order? `txid_current()` gives start order. A commit-order column may need `pg_current_xact_id()` with `track_commit_timestamp = on`.

### acked-commits-survive-crash — Acknowledged work survives node and database kills

| | |
|---|---|
| **Priority** | P0 |
| **Type** | Safety |
| **Property** | Every turn that the client received as completed (non-stream response, or final SSE chunk) has its assistant entry in `entries` after any node kill, database restart or partition. |
| **Invariant** | `Always` in `finally_`: for each acked turn id, the stored assistant text equals the text the client saw. `Sometimes(a node or the database was killed while an acked turn was in flight)` proves the fault window was hit. |
| **Antithesis Angle** | Kill points fall between `append_entry!`, `complete_task` and the HTTP reply. PostgreSQL kill and partition exercise the Ecto pool reconnect and the `rescue` paths in `Storage.commit`. |
| **Why It Matters** | REQ-DUR-01..05 say all commits are durable. A reply sent before commit is silent data loss. |

**Open Questions:**

- Does the gateway reply before or after the assistant entry commits? (Code path: `gateway/router.ex` non-stream and SSE.)
- Which streaming deltas count as acked? The workload treats only the final text as acked.

### live-overlay-loss-bounded — Staged live values never move backward and never shadow the database after quiet

| | |
|---|---|
| **Priority** | P2 |
| **Type** | Safety |
| **Property** | A staged `pi.live` value never overwrites a newer committed value, and after faults stop each node's view of a document equals the committed value. |
| **Invariant** | Two `Always` checks. (1) `live-revision-no-regress` (anytime, SQL): within one turn, each new `pi.live` revision extends the previous one (the streamed text only grows). (2) `live-overlay-matches-db` (in `eventually_`): `get_state` on every node returns the committed `pi.live` value. `Sometimes(flush failed during a database partition and later succeeded)` for the retry path. Flush interval: 1 s. |
| **Antithesis Angle** | Partition between node and PostgreSQL during `flush_now!`. The pinned ETS overlay never expires, so a failed flush leaves a node-local value shadowing the database. |
| **Why It Matters** | UI state shown to users and `get_state` results depend on it. Impact is lower than entry loss. |

**Open Questions:**

- Does a failed flush keep the pending item and retry? `Storage.commit` keeps items on `{:error, _}` and on rescue, but the flusher loop only logs.
- Is `pi.live` cumulative within a turn (each value extends the last)? Check (1) depends on it.
- The claim "only deltas from the last 1 s are lost" has no check: the workload cannot see when a kill happened. A SUT-side hook at flush time could record it.

---

## Category B: Transcript correctness

### transcript-tool-pairing-wellformed — Every tool call has exactly one result in the provider-visible history

| | |
|---|---|
| **Priority** | P0 |
| **Type** | Safety |
| **Property** | In every request that the machine sends to the provider, each assistant `tool_call` id has exactly one `tool` result directly after it, no `tool` result lacks its call, and no user entry splits a call from its result. |
| **Invariant** | `Always`, checked by the fake LLM on every incoming request (workload-only). Providers return HTTP 400 for a violation (comment in `Conversation.Machine` above the pairing repair), so the fake LLM mimics that check. `Always` fits because one malformed request is a failure. |
| **Antithesis Angle** | Kill during a tool batch, `cancel`, `steer`, `compact` and failover happen at random points between the assistant entry and the last result. `Context.derive` fills a missing result with a synthetic one (`missing_tool_result`); the property tests that this repair is complete and creates no duplicate. |
| **Why It Matters** | A malformed history makes every later turn of the conversation fail. This is a permanent break of the conversation. |

**Open Questions:**

- Can `cancel` and a finishing tool both append a result for the same call id? The machine is single-process, so the order is serialized, but the late `{ref, result}` message arrives in `:idle` and is dropped. Not tested under kill.

### tool-call-executes-at-most-once — A tool call runs at most once

| | |
|---|---|
| **Priority** | P0 |
| **Type** | Safety |
| **Property** | For each tool call id produced by the model, the tool's side effect happens at most once, across machine crash, node loss, resume and failover. |
| **Invariant** | `Always`: a call-counting tool server (in the fake LLM container) sees each probe token at most once. `Sometimes(a turn resumed after attempt >= 1 and had issued tool calls)` for coverage. |
| **Antithesis Angle** | Kill after the tool ran and before the result entry committed. Resume re-derives context and does not re-run the tool (synthetic result), unless two runners exist. Doc 26 says "a resumed turn may repeat tool calls", which conflicts with a first reading of the code. |
| **Why It Matters** | Tools run shell commands and file edits. A repeated call is a repeated real-world action. |

**Open Questions:**

- Which resume path repeats a tool call, as doc 26 says? `(partial: no repeat path found in machine.ex; the netsplit case in one-turn-runner-per-conversation is the likely source)`
- MCP servers are now scoped per conversation (`MCP.Manager.declare_tools/1`, commit `f81cbde`). Does the call-counting server need to be registered per conversation, or can it stay `:global`?

---

## Category C: Recovery and liveness

### orphaned-turn-resumes-after-node-loss — A turn interrupted by a node loss or machine restart reaches a terminal state

| | |
|---|---|
| **Priority** | P0 |
| **Type** | Liveness |
| **Property** | After faults stop, every accepted root `pi.generation` task reaches a terminal state, without a new client request. This includes tasks in `running`, `pending` and `sleeping` when their machine or node died. |
| **Invariant** | `Always` in `eventually_` (faults paused, wait 60 s virtual time, no API calls): no root `pi.generation` task remains in `pending`, `running` or `sleeping`. A task in `waiting` is excluded while its children are non-terminal. `Sometimes(turn completed with attempt >= 1)` and `Sometimes(task found in sleeping after machine restart)` confirm the hard paths. Liveness at quiescence uses `Always` because the claim is "never stuck once faults stop"; `Sometimes` alone cannot fail. |
| **Antithesis Angle** | Kill the owner node mid-turn; kill during `sleeping_backoff` (rate limit from fake LLM); kill during `awaiting_children`. Horde may not restart the machine (the repo's own cluster test says so). Run with node hang as well as kill: a hung owner stays in `Node.list()` and keeps its task. |
| **Why It Matters** | REQ-CLU-03 says the system SHALL restart the machine and resume. A stuck turn leaves the user with no answer and no error. |

**Open Questions:**

- Suspected gap: `reconcile_on_open!` ignores `sleeping`; `GenerationWakeWorker` makes the task `pending` and does not notify the machine; only `Machine.resume_pending/1` (called by `schedule.ex`) resumes a pending task on a running idle machine. Unvalidated. `(partial: code path confirmed at 2c09e92, no repro)`
- Is a new request an accepted way to resume (the cluster test calls `ensure_started`)? REQ-CLU-03 says no request is needed. `(needs human input)`
- Must a hung owner lose its `running` task after a lease timeout? No lease or heartbeat exists. `(needs human input)`

### parent-wakes-when-children-settle — A parked parent turn resumes when its children settle

| | |
|---|---|
| **Priority** | P0 |
| **Type** | Liveness |
| **Property** | A task in `waiting` whose watched children are all terminal (or one failed under `fail_fast`) becomes `pending` and its turn continues. A `completing` task with no live children completes. No wake-up is lost when the child settles, its node dies, or the parent machine restarts. |
| **Invariant** | Two `Always` checks in `eventually_`: `waiting-parent-woken` (no `waiting` task has all watched children terminal) and `completing-parent-settled` (no `completing` task has zero live children). `Sometimes(child settled while the parent machine was down)` and `Sometimes(fail_fast child failure woke the parent)`. |
| **Antithesis Angle** | The race between `wait_for_children` and a child settling is solved with the parent row lock. Node kill splits `complete_task` (database commit) from `{:task_woken}` (message). Horde restart and the 5 s poll are the repair path. |
| **Why It Matters** | Delegation is the framework's headline claim (doc 27 Part 4). A lost wake-up hangs the parent forever. |

**Open Questions:**

- Does a woken parent with no machine get resumed? `resume_or_idle` handles a `pending` task in phase `awaiting_children` at machine start, but nothing starts the machine (same gap as `orphaned-turn-resumes-after-node-loss`).

### one-turn-runner-per-conversation — Only one machine runs a turn for a conversation

| | |
|---|---|
| **Priority** | P0 |
| **Type** | Safety |
| **Property** | At any time at most one machine runs a turn for a given conversation, even during a partition or Horde handoff. |
| **Invariant** | Three `Always` checks. (1) `one-in-flight-provider-request`: the fake LLM never sees two in-flight requests with the same conversation tag. (2) `one-running-root-task`: at most one root `pi.generation` task per conversation is `running` (SQL). (3) `one-reply-per-user-entry`: each user entry has at most one assistant reply per turn. Optional SUT hook: `Always(Locator.whereis(conv) == self())` before a tool runs. `Sometimes(a partition separated the owner node from the other two during a turn)`. |
| **Antithesis Angle** | Partition between nodes while both can reach PostgreSQL. `owned_by_other_live_node?/1` uses `Node.list/0`, so each side may treat the other as dead, reset the task and re-run it. Horde is eventually consistent. The code documents "a netsplit can briefly allow two machines for one conversation". |
| **Why It Matters** | Two runners double-execute tools and interleave entries (REQ-CLU-02, REQ-CLU-04). The property will probably fail until a fencing token or lease check exists. A failure is the useful result. |

**Open Questions:**

- Is brief double execution an accepted limit? The docs call it "brief". The decision decides whether this property blocks release. `(needs human input)`
- Does the task row lease use `owner_node` alone (no expiry)? Yes in `reconcile_on_open!`. No heartbeat found.
- Provider requests carry no conversation id. The tag must be planted in the system prompt or first user message of every conversation, including child conversations that subagents create. Can the workload set the prompt of a child conversation?
- Can a background scheduled run and a user turn be `running` on one conversation at the same time by design? If yes, check (2) must count user turns only.

### restart-limit-terminates-crash-loop — A crash loop ends in `failed` and does not starve other conversations

| | |
|---|---|
| **Priority** | P1 |
| **Type** | Safety |
| **Property** | A task whose machine keeps dying ends as `failed` with `restart_limit_exceeded` after at most `restart_limit + 1` attempts, and the shared Horde restart budget (100 per 5 s) stays available to other conversations. |
| **Invariant** | Two `Always` checks: `attempt-within-limit` (`attempt <= restart_limit + 1` for every task, using the task's own `restart_limit`) and `over-limit-is-failed` (a task with `attempt > restart_limit` is `failed`). `Sometimes(restart_limit_exceeded reached)`. |
| **Antithesis Angle** | Repeated kills of the same conversation's node, or a poisoned scripted response that crashes the machine. Recovery that raises stops with a `:shutdown` reason by design to save the budget. Scheduled runs use `restart_limit: 2` (`schedule.ex`), so a `catch_up: true` schedule reaches the limit after 3 attempts. That is the cheapest target. Scheduled runs with `catch_up: false` are cancelled at the first restart (`abandon_on_restart`), so they never reach the limit. |
| **Why It Matters** | Without it, one bad conversation can exhaust the supervisor and take down machine restarts for all conversations. |

**Open Questions:**

- How to make the crash loop reachable for user turns (limit 5)? Random kills rarely hit the same conversation six times. `(partial: catch_up schedules reach the limit after 3 attempts; no poison input for user turns found)`

### drain-keeps-accepted-turns — SIGTERM loses no accepted turn

| | |
|---|---|
| **Priority** | P1 |
| **Type** | Safety |
| **Property** | After SIGTERM a node returns 503 for new work, lets running turns finish within `drain_timeout_ms` or hands them over, and every turn it had accepted reaches a terminal state. |
| **Invariant** | Two `Always` checks: `no-accept-after-drain` (no request is accepted with 2xx after `/ready` returns 503 on that node) and `drained-turns-terminal` (every accepted turn is terminal at quiescence). `Sometimes(a turn was running when SIGTERM arrived and finished on another node)`. |
| **Antithesis Angle** | Graceful node termination during a turn, with other nodes partitioned or hung. |
| **Why It Matters** | REQ-CLU-07. It is the rolling-update path in Kubernetes. |

**Open Questions:**

- Does `Drain` close the window between `accepting?` check and machine start? A request that passed the check before `stop_accepting` runs the turn on a stopping node.

### cancel-settles-subtree — Cancel stops the turn and all its descendants

| | |
|---|---|
| **Priority** | P1 |
| **Type** | Safety |
| **Property** | After `cancel` and a short grace period, the root task is `cancelled`, every non-background descendant task is terminal, and no child machine issues further provider requests. |
| **Invariant** | Two `Always` checks in `eventually_`: `cancelled-descendants-terminal` (descendant tasks terminal) and `cancelled-child-silent` (the fake LLM sees no request tagged with the child conversation after the grace period). |
| **Antithesis Angle** | Cancel races with child settle, with node kill, and with `fail_fast` wake. Doc 26 lists "a subagent killed by `Task.async_stream` leaves its task `running`" as a past defect. |
| **Why It Matters** | A leaked child keeps spending tokens and may keep editing files. |

**Open Questions:**

- Is the child machine stop (`stop_subagents`) reliable when the child runs on another node?

### provider-fault-never-wedges-turn — Provider errors and hangs end the turn in a terminal state

| | |
|---|---|
| **Priority** | P1 |
| **Type** | Liveness |
| **Property** | HTTP 5xx, HTTP 429, a malformed or truncated stream, a closed connection and a provider that never answers each end the turn as `failed` (or retry up to 3 times for 429), and the machine returns to `:idle`. |
| **Invariant** | Two `Always` checks in `eventually_`: `no-wedged-llm-state` (no machine stays in `streaming_llm` or `sleeping_backoff` without a live provider request) and `no-running-task-on-idle-machine` (no root task stays `running` with an idle machine). `Sometimes(retry cap of 3 reached)`. |
| **Antithesis Angle** | Network faults between nodes and the fake LLM, and scripted fake-LLM faults. The machine's `DOWN` and `{:error, _}` handlers differ in what they settle. The 429 retry counter (`retry_count`) is in machine memory, so a restart during backoff starts a fresh count of 3; `restart_limit` still bounds the total. |
| **Why It Matters** | A wedged machine blocks the conversation. Providers set a 120 s receive timeout (`ai/providers/http.ex`), so a silent hang should end in an error. The property tests that it does. |

**Open Questions:**

- Does a stream that keeps sending data but never finishes (no total deadline, only a per-read receive timeout) end the turn? `(partial: receive_timeout 120 s confirmed at 2c09e92; total-duration limit not found)`

### db-hang-does-not-wedge-node — A PostgreSQL hang or partition does not leave a node unable to serve

| | |
|---|---|
| **Priority** | P1 |
| **Type** | Liveness |
| **Property** | After a PostgreSQL hang or a node-to-database partition heals, every node accepts new turns again and completes them, and the Horde restart budget is not exhausted by machines that crashed on database timeouts. |
| **Invariant** | `Always` in `eventually_`: on each node, `/ready` returns 200 and a probe turn completes within 30 s. `Sometimes(a turn was in flight while PostgreSQL was unreachable and later completed)`. |
| **Antithesis Angle** | Database hang during shared-workspace edits, which hold a transaction and a pool connection for up to 120 s (`env/shared.ex`), with the default pool of 10 connections per node (`POOL_SIZE`). Many machines that hit Ecto queue timeouts at once may crash and restart together. |
| **Why It Matters** | One slow database operation can block every writer on a node. No other property checks that the node recovers as a whole. |

**Open Questions:**

- Do machines crash or return errors when the Ecto queue times out? If they crash, how many restarts per 5 s does one database hang cause?
- Does `/ready` check the database? If not, the probe turn is the only signal.

---

## Category D: Cluster coordination

### scheduled-fire-at-most-once — A schedule fire never starts two runs

| | |
|---|---|
| **Priority** | P0 |
| **Type** | Safety |
| **Property** | For each `(schedule_id, fire_at)` at most one run task exists, across node kill, Oban leader change and clock jumps. |
| **Invariant** | `Always` in `anytime_`: count of run tasks per `(schedule_id, fire_at)` is at most 1. `Sometimes(the Oban cron leader changed between tick and run)`. |
| **Antithesis Angle** | Duplicate tick, retried job, `Lifeline` rescue, kill between claim and `store_run`. The design relies on the Oban unique key plus a conditional `last_fire_at` update. |
| **Why It Matters** | Each fire runs an agent turn with tools and token cost. A duplicate is a repeated real-world action. Doc 27 lists this exact test in its verification plan. |

**Open Questions:**

- Does a pruned Oban job lose uniqueness? The moduledoc says the claim covers it (`last_fire_at`). Webhook fires have no ordered minute and rely on the unique key and `Idempotency-Key` only.

### scheduled-fire-eventually-runs — A due fire inside the grace window gets a run

| | |
|---|---|
| **Priority** | P1 |
| **Type** | Liveness |
| **Property** | After faults stop, every due `fire_at` of an active cron schedule has a run task, where "due" means: any `fire_at` for a `catch_up: true` schedule, or a `fire_at` that a node ticked within the 2-minute grace window for a `catch_up: false` schedule. |
| **Invariant** | `Always` in `eventually_`: each due `fire_at` up to now minus a margin has exactly one run task. A run that `abandon_on_restart` cancelled counts as a run. `Sometimes(a clock jump crossed a fire minute)`. |
| **Antithesis Angle** | Late tick, clock jitter, Oban leader loss, kill between tick and run job. With `catch_up: false` a tick that is more than 2 minutes late skips the fire by design (`schedule.ex`), so a long outage or a clock jump forward must not count as a missed fire. |
| **Why It Matters** | A lost fire is a silent missed job. Lower impact than a duplicate because nothing runs twice. |

**Open Questions:**

- Clock faults are often disabled. `(needs human input)`
- The workload cannot see which ticks ran inside the grace window without reading `oban_jobs`. Is `oban_jobs` (or the schedule's `last_fire_at`) enough to define "due" for `catch_up: false`?

### gateway-session-single-conversation — One session id maps to one conversation

| | |
|---|---|
| **Priority** | P1 |
| **Type** | Safety |
| **Property** | Concurrent first requests with the same `(principal, x-session-id)` through different nodes end up on one conversation, which survives node restarts. The losing request's conversation is deleted. |
| **Invariant** | Two `Always` checks: `one-session-row` (after N parallel first requests, `gateway_sessions` has one row for the key and all N replies stored entries in the same conversation) and `no-orphan-conversation` (at quiescence every conversation created by the run has a `gateway_sessions` row or entries). |
| **Antithesis Angle** | Race of `create` on three nodes, kill between creating the conversation and the insert, kill between insert and delete of the loser. The router's `:global.trans` lock on the session key does not hold across a partition. |
| **Why It Matters** | A split session means lost context for the client (REQ-PG-05). |

**Open Questions:**

- None. (`create_fun` only inserts the conversation row; the loser's delete cannot race a started machine. See the evidence file.)

### doc-reads-monotonic-per-node — A node never serves an older document than it served before

| | |
|---|---|
| **Priority** | P1 |
| **Type** | Safety |
| **Property** | A reader on one node never sees an older revision of `pi.agent` or `pi.usage` than it saw before from that node. |
| **Invariant** | `Always` in `anytime_`: per node and document, the `seq` returned by `get_state` is non-decreasing. |
| **Antithesis Angle** | Partition of PubSub between nodes, cache eviction and reload, pinned overlays. A cache refill from the database after a partition may return a value older than a pinned overlay. |
| **Why It Matters** | A permission mode or tool list that moves backward on one node makes behavior inconsistent within a session. |

**Open Questions:**

- None

### doc-staleness-bounded-across-nodes — Cross-node document reads converge within the cache TTL

| | |
|---|---|
| **Priority** | P1 |
| **Type** | Liveness |
| **Property** | After a commit on node A, node B returns the new value within 5 s (cache TTL) plus 2 s margin while the nodes are connected (REQ-CLU-05), and after quiet all nodes return the latest value. |
| **Invariant** | `Always` in `eventually_`: all nodes return the latest committed `seq` for each document. `Sometimes(a node served a value older than the database)` confirms the stale path is reached. |
| **Antithesis Angle** | Partition of PubSub between nodes. Invalidation is best effort, so TTL is the only repair. Pinned overlays never expire. |
| **Why It Matters** | A stale `pi.agent` shows an old permission mode or tool list to a turn on another node. |

**Open Questions:**

- Is stale `pi.agent` allowed to authorize a tool after the mode was lowered on another node? This links to `permission-gate-never-bypassed`.
- `doc.ex` `ttl/0` returns `:infinity` when `Node.list() == []`. A node that a partition leaves alone never expires its cache. Acceptable? `(needs human input)`

### agent-doc-tools-no-lost-update — Concurrent tool declarations and configuration keep every tool

| | |
|---|---|
| **Priority** | P1 |
| **Type** | Safety |
| **Property** | When `MCP.Manager.declare_tools/1` (machine start, ACP session) and `session.configure` change the `pi.agent` tool list of one conversation at the same time, from one node or several, the final list contains every tool that each writer added. |
| **Invariant** | `Always` in `eventually_`: the committed `pi.agent` `tools` list of each workload conversation contains every MCP tool registered for it and every tool set by `session.configure`. `Sometimes(two tool-list writes on one conversation overlapped)`. |
| **Antithesis Angle** | `declare_tools/1` reads the tool list with `Doc.snapshot` (cache first, outside the transaction), then writes the whole `"tools"` key with `configure_agent!`. `configure_agent!` locks the row but merges the stale list. `:global.trans` serializes `declare_tools` calls only, and a partition splits `:global`. A stale cache makes the window larger; the TTL is `:infinity` on an isolated node. |
| **Why It Matters** | A lost tool declaration hides MCP tools from the model, or brings back a tool that `session.configure` removed. Added at `2c09e92`; the code is new since the first research pass. |

**Open Questions:**

- How does the workload trigger `declare_tools/1` on demand? Machine start and an ACP session with `mcpServers` are the known callers.
- Is a `session.configure` that sets `tools` meant to replace the list (then a later `declare_tools` that adds MCP tools back is correct)?

---

## Category E: Idempotency and interfaces

### submit-idempotent-by-request-id — A retried submit does not create a second turn

| | |
|---|---|
| **Priority** | P1 |
| **Type** | Safety |
| **Property** | N submits with the same `request_id` (client retry after timeout or failover) create one user entry and one generation task. |
| **Invariant** | `Always`: count of user entries and generation tasks per request token is at most 1. |
| **Antithesis Angle** | Network partition and node kill between submit and reply cause retries. |
| **Why It Matters** | Doc 10 §6.2 documents an idempotency key. A duplicate turn repeats tools and cost. |

**Open Questions:**

- Is `request_id` still a requirement? Only the schema module `durable/schemas/submission.ex` mentions `submissions`; no code writes it, and `request_id` in `lib` refers to UI permission requests only. The feature looks absent, so this is an implementation task before it is an Antithesis property. `(needs human input)`
- The submit handler writes the user entry and creates the task in separate transactions. A kill between them leaves an entry without a task (see `submit-entry-and-task-atomic`).

### client-disconnect-keeps-turn-durable — A dropped client does not abort or corrupt the turn

| | |
|---|---|
| **Priority** | P1 |
| **Type** | Safety |
| **Property** | When the HTTP client of an SSE or non-stream request disconnects or times out, the turn still reaches a terminal state, its entries are stored, and the machine stays healthy. |
| **Invariant** | `Always` in `eventually_`: the task is terminal and a stored assistant entry (or a `failed` task with a reason) exists for every turn whose request started; `session.get_state` on the owner answers `:idle` within 5 s. |
| **Antithesis Angle** | Network faults between workload and node at random points in the stream. |
| **Why It Matters** | A client that times out and retries starts a second turn if submit has no idempotency key (see `submit-idempotent-by-request-id`). A past review (doc 24, older commit) described a non-stream gateway path that returns HTTP 500 on timeout while the turn continues; not re-checked at this commit. |

**Open Questions:**

- Does the gateway process or the machine own the SSE stream? A gateway process crash must not kill the machine.

### event-seq-monotonic-per-watcher — Watch streams deliver in order and without loss after reconnect

| | |
|---|---|
| **Priority** | P2 |
| **Type** | Safety |
| **Property** | A `session.watch` or AG-UI consumer sees event `seq` values in increasing order and, after reconnect, a snapshot that is consistent with the stored state. |
| **Invariant** | Two `Always` checks per consumer: `watch-seq-increasing` (`seq` strictly increases between snapshots) and `watch-snapshot-not-behind` (the post-reconnect snapshot `seq` is at least the last event `seq` seen). |
| **Antithesis Angle** | Connection cuts and node hangs mid-stream. Mostly in-process logic, covered by a unit property (REQ-PBT-07). Implement last: it needs an RPC client and adds little over the unit property. |
| **Why It Matters** | UI consistency. Lower impact. |

**Open Questions:**

- Is the in-process ack-clock (K = 2) testable only through TCP? Workload needs an RPC client.

---

## Category F: Tool, workspace and task safety

### permission-gate-never-bypassed — A tool never runs outside the mode ceiling of its caller

| | |
|---|---|
| **Priority** | P1 |
| **Type** | Safety |
| **Property** | A remote caller clamped to `accept-edits` never causes an `exec` or `fs_write` tool to run when the effective mode forbids it, whatever the interleaving with `session.configure`, handoff, subagent spawn, resume or failover. |
| **Invariant** | `Always`: the fake LLM asks for `bash` and `write`; the call-counting tool server and a probe file show no side effect while the mode is `plan` or `accept-edits` for `exec`. Optional SUT hook: `Always(rank(effects) <= rank(mode))` before `SandboxRunner` starts. |
| **Antithesis Angle** | Mode change races with tool dispatch. A resumed turn or a stale cached `pi.agent` on another node may use an older mode. A child task inherits no ceiling in an older defect (doc 26). |
| **Why It Matters** | Security boundary. The pure decision function has a property test; the interleavings do not. |

**Open Questions:**

- Is a tool that was allowed at `before_tool` and runs after a mode drop a violation? The machine decides at `before_tool` only. `(needs human input)`

### shared-file-lock-excludes-concurrent-edits — Two nodes cannot lose an update on one shared file

| | |
|---|---|
| **Priority** | P2 |
| **Type** | Safety |
| **Property** | Concurrent `edit` and `write` calls from different nodes on one file in a `shared` workspace serialize (REQ-WS-05, REQ-SAFE-05) and no update is lost. |
| **Invariant** | `Always`: after N concurrent appends by tagged edits, the file contains all N tags. |
| **Antithesis Angle** | The advisory lock lives in a PostgreSQL transaction that covers the file write. A database partition or kill during the write releases the lock while the file operation may continue. |
| **Why It Matters** | Lost edits in a shared repository. Needs an extra shared volume container. |

**Open Questions:**

- Can one volume be mounted on three containers in the Antithesis environment? `(partial: Docker Compose volumes are supported; a volume shared by several containers is not described)`

### scratch-workspace-swept-after-owner-loss — Orphan scratch directories are removed

| | |
|---|---|
| **Priority** | P2 |
| **Type** | Liveness |
| **Property** | A scratch workspace of a task that ended while no machine ran is removed by the sweep (REQ-WS-03). |
| **Invariant** | `Always` in `eventually_`: no scratch directory exists for a terminal task after `scratch_ttl_hours` (shortened). |
| **Antithesis Angle** | Node kill during a turn with a scratch workspace. |
| **Why It Matters** | Disk leak. Low impact. |

**Open Questions:**

- Can `scratch_ttl_hours` be shortened below one hour? The sweep computes `scratch_ttl_hours * 3600` (`env/workspace.ex`), so a fractional value gives a float. Not checked whether the comparison accepts it.

### task-fsm-terminal-absorbing — Terminal task states never change

| | |
|---|---|
| **Priority** | P1 |
| **Type** | Safety |
| **Property** | A task in `completed`, `failed`, `aborted`, `cancelled` or `orphaned` never changes status or result, `attempt` never decreases, and `updated_seq` never decreases, under concurrent workers, wake jobs and recovery. |
| **Invariant** | `Always` in `anytime_`: a test-only `AFTER UPDATE` trigger on `tasks` writes `(id, old status, new status, old attempt, new attempt, old updated_seq, new updated_seq)` to an audit table; the check asserts that no row leaves a terminal status and no counter decreases. Polling `tasks` alone misses a terminal → running → terminal change between two polls. |
| **Antithesis Angle** | Stale Oban wake job after cancel, double `complete_task`, recovery racing a late child settle. |
| **Why It Matters** | A task that leaves a terminal state replays work or hides a failure. A unit property covers the transition matrix; this covers concurrent interleavings. |

**Open Questions:**

- None

---

## Category G: Added after evaluation

Gaps found by the coverage-balance and wildcard lenses (see `evaluation/synthesis.md`). `provider-fault-never-wedges-turn` moved to Category C. The 2026-11-04 review added `db-hang-does-not-wedge-node` (Category C) and `agent-doc-tools-no-lost-update` (Category D).

### submit-entry-and-task-atomic — An accepted submit always has a task, or the client sees an error

| | |
|---|---|
| **Priority** | P1 |
| **Type** | Safety |
| **Property** | Every user entry written by an accepted `submit` (queue mode) has a generation task, or the caller received an error. No user entry stays without a turn after a crash between the steps. |
| **Invariant** | `Always` in `eventually_`: each user entry created by the workload's submit has a root `pi.generation` task created after it, or the workload recorded an error for that submit. |
| **Antithesis Angle** | Kill between `append_entry!`, `create_task` and `start_task`. These are three transactions in the idle submit handler. |
| **Why It Matters** | A user message with no turn means no answer and no error. The message also changes the context of the next turn. |

**Open Questions:**

- Is the user entry meant to survive a failed submit (the next turn sees it)? `(needs human input)`

### background-compaction-concurrent-with-turn — Background compaction never splits a live tool batch

| | |
|---|---|
| **Priority** | P2 |
| **Type** | Safety |
| **Property** | `CompactionWorker` (Oban, outside the machine) running while a turn executes tools never produces a derived context with a split or missing tool pair. |
| **Invariant** | `Always`: the `transcript-tool-pairing-wellformed` check on the fake LLM, in runs where background compaction is enabled with a low threshold. |
| **Antithesis Angle** | The worker computes a cut point from a snapshot of `entries` while the machine appends results. The machine's own compaction waits for `:idle`, the worker does not. |
| **Why It Matters** | Same permanent break as in `transcript-tool-pairing-wellformed`. |

**Open Questions:**

- Does the cut stay in the older prefix when the tail holds an unfinished batch? Unit property covers static transcripts only.
