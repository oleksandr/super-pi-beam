# submit-idempotent-by-request-id

## Evidence trail
- Doc 10 §6.2: `session.submit` takes `request_id` ("idempotency key").
- Migration `20261029000001`: `submissions` table with `unique_index(:submissions, [:conversation_id, :request_id])`.
- Code search (`grep -i submission`, `grep request_id` in `lib`): only the schema module mentions `submissions`; no writer. `rpc/server.ex` has no `request_id` handling for submit. The idle submit path appends a user entry and creates a task with no key.

## Failure scenario
Client times out (machine reply comes only at turn end, default call timeout 30 s) and retries. A second user entry and a second turn run.

## Note
This may be a plain unit-test finding. Check with a deterministic test before using fault-injection budget. If the feature is absent, drop the property or turn it into an implementation task.

## Check
Workload submits the same `request_id` N times, some after killing the owner node. `Always`: one user entry and one task per `request_id`.

## Instrumentation
Existing: none.

## Open questions
- Is `request_id` still a requirement? `(needs human input)`
- The user entry and the task are written in separate transactions (see `submit-entry-and-task-atomic`).

### Investigation Log

#### Is `request_id` implemented?

- 2026-11-04. Examined: all modules under `lib/super_pi` for `submission`, `Submission` and `request_id`; migration `20261029000001`.
- Found: only `durable/schemas/submission.ex` and the migration mention `submissions`. Every `request_id` in `lib` belongs to UI permission requests (`event.ex`, `cli.ex`), not to submit.
- Not found: a writer or reader of `submissions`, or a submit path that takes an idempotency key.
- Conclusion: `(needs human input)`. The feature is absent. The owner decides whether to build it (then this property tests it) or drop the requirement.
