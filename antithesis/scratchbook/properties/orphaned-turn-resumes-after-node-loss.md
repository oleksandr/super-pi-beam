# orphaned-turn-resumes-after-node-loss

## Evidence trail
- REQ-CLU-03 and REQ-FSM-03/04 (docs 10, 26).
- `cluster_test.exs` "node failure" comments: Horde usually restarts the machine on a survivor, but "in some runs it does not (observed when the first node of the Horde cluster dies: the survivors drop the child and start nothing)". The test then calls `ensure_started` to start the machine, which is a client-side poke.
- Sleeping path: `TaskEngine.sleep_until` sets `sleeping` and inserts an Oban wake job. `GenerationWakeWorker.perform` calls `wake_sleeping_task` (to `pending`) and sends nothing to the machine. `reconcile_on_open!` only touches `running`, `waiting`, `completing`. `resume_or_idle` finds `pending` tasks at machine start and on `Machine.resume_pending/1`, which only `schedule.ex` calls.

## Suspected scenario (unvalidated)
1. Turn hits HTTP 429, task goes `sleeping`, machine in `:sleeping_backoff`.
2. Node dies. Horde restarts the machine on a survivor. `reconcile_on_open!` ignores `sleeping`. `resume_or_idle` finds no `pending` task. Machine goes `:idle`.
3. Oban wake job fires. Task becomes `pending`. Nobody tells the idle machine.
4. A later user submit creates a new task. The old pending task stays pending until the next machine start or a `resume_pending` cast (only `schedule.ex` sends it). A live machine in `:sleeping_backoff` wakes itself by `state_timeout`, so the gap needs a machine restart during backoff (reviewer confirmed the code path).

## Workload design
Fake LLM returns 429 with a short `retry-after` for chosen turns, and slow streams for others. Faults kill nodes during `sleeping_backoff`, `streaming_llm`, `executing_tools`. `eventually_` waits for quiet, does not call the API, then queries `tasks` for root `pi.generation` rows in `pending|running|sleeping`. Asserts none remain.

## Instrumentation
Existing: none. Missing: a `Sometimes` anchor in `resume_or_idle` when `task.attempt >= 1` and a `Sometimes` when a `sleeping` task is found at recovery. Workload can see both from SQL, so SUT hooks are optional.

## Open questions
- Suspected sleeping gap. `(partial: code path confirmed at 2c09e92, no repro)`
- A new request as a legal trigger or not (REQ-CLU-03 says no). `(needs human input)`
- Must a hung owner lose its `running` task after a lease timeout? `(needs human input)`
- Resolved 2026-11-04: the Oban wake job commits in the same transaction as the `sleeping` transition, so it is stored in PostgreSQL and any node's Oban can run it after the owner dies.

## Fault variant added by evaluation (wildcard lens)
Node hang instead of kill. A hung node stays in `Node.list()`, so `owned_by_other_live_node?/1` keeps its `running` task out of recovery. Survivors do not reset it. The turn waits until the node returns. Run the workload with node hang as well as kill, and decide whether a hung owner must lose its task after a lease timeout. `(needs human input)`

### Investigation Log

#### Suspected gap: a sleeping task is not resumed after a machine restart

- 2026-11-04. Examined: `durable/task_engine.ex` `reconcile_on_open!/1`; `workers/oban_workers.ex` `GenerationWakeWorker.perform/1`; `conversation/machine.ex` `resume_or_idle/1`, `resume_pending/1` and its callers.
- Found: `reconcile_on_open!` selects `status == "running"` tasks and `waiting` parents; it does not select `sleeping`. `GenerationWakeWorker` moves the task out of `sleeping` and sends no message to a machine. `resume_or_idle` runs at machine start; the `:resume_pending` cast has one caller, `schedule.ex`.
- Not found: a repro. Any other path that tells an idle machine about a new `pending` task.
- Conclusion: `(partial)`. Code path confirmed; a deterministic ExUnit test can confirm it without Antithesis.

#### Is a new client request an accepted way to resume?

- 2026-11-04. Examined: `test/super_pi/cluster_test.exs` node-failure tests; REQ-CLU-03 (doc 10).
- Found: test comments say survivors sometimes start nothing "until the next request calls `ensure_started`", and the test calls `ensure_started` itself. REQ-CLU-03 says the system restarts the machine and resumes.
- Not found: a decision record that accepts the client poke as the resume path.
- Conclusion: `(needs human input)`. The owner decides whether the test or the requirement is the target.

#### Must a hung owner lose its running task after a lease timeout?

- 2026-11-04. Examined: `owned_by_other_live_node?/1` in `durable/task_engine.ex`; `start_task/1`.
- Found: liveness is `owner in Node.list()`. No heartbeat, lease expiry or fencing token exists.
- Not found: any requirement that states how long a hung owner may keep a task.
- Conclusion: `(needs human input)`. The answer decides whether a hang that outlasts the quiet period is a failure.
