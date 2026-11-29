# submit-entry-and-task-atomic

## Evidence trail
Found by the coverage-balance lens. `machine.ex` idle `{:submit, mode, text, opts}` handler: `Storage.append_entry!` (user message), then `TaskEngine.create_task`, then `TaskEngine.start_task`. Three transactions, no wrapper. The caller's reply comes at turn end.

## Failure scenarios
- Kill after the user entry: entry with no task. Recovery (`resume_or_idle`) resumes only tasks, so no turn runs. The next turn includes the orphan message in its context.
- Kill after `create_task`: task is `pending`. Resumed at the next machine start (covered by `orphaned-turn-resumes-after-node-loss`).

## Check
Workload tags every submit. After quiet, each user entry with a tag has a root task created after it, or the workload logged an error for it.

## Instrumentation
Existing: none. Missing: none needed.

## Open questions
- Is the user entry meant to survive a failed submit (the next turn sees it)? `(needs human input)`

### Investigation Log

#### Is the user entry meant to survive a failed submit?

- 2026-11-04. Examined: `conversation/machine.ex` idle `{:submit, ...}` handler; passive `:write` submission comment.
- Found: three calls in order (`Storage.append_entry!`, `TaskEngine.create_task`, `TaskEngine.start_task`), each its own transaction. A passive `:write` submission appends a user entry without a turn by design, so an entry without a task is a legal state for `:write`.
- Not found: a rule for `:queue` submits whose task was never created.
- Conclusion: `(needs human input)`. The owner decides whether an orphan `:queue` entry is a defect or an accepted `:write`-like state.
