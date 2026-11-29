# parent-wakes-when-children-settle

## Evidence trail
- Doc 27 Part 4 describes non-blocking delegation. `TaskEngine.wait_for_children/4` locks the parent row; a settling child takes the same lock in `reconcile_parent_after_child_settled!/2`. The module doc states "No lost wakeup".
- Wake notice `{:task_woken, id}` is sent after commit to the machine found with `Locator.whereis`. If the machine is gone, the woken task waits for the next machine start. The machine also polls every `await_poll_ms` (5 s) in `:awaiting_children`.
- `reconcile_on_open!` re-checks `waiting` parents and `completing` parents.

## Failure scenario
Child settles while the parent machine is down and no restart happens (see Horde note in `orphaned-turn-resumes-after-node-loss`). Parent is `pending` (woken) with no machine.

## Workload design
Fake LLM scripts `delegate_subagent` calls with children that finish quickly or slowly, one failing. `eventually_`: no `waiting` task with all watched ids terminal; no `completing` task without live children; no root task stuck `pending`.

## Instrumentation
Existing: none. Optional anchor: `Sometimes` in `await_check` when the poll (not the message) woke the parent.

## Open questions
- `resume_or_idle/1` handles a `pending` task in phase `awaiting_children` at machine start, but nothing starts the machine (same gap as `orphaned-turn-resumes-after-node-loss`).
- Child settled while parent node is partitioned: does the message get lost and the 5 s poll repair it? Needs the poll running, which needs the machine alive.
