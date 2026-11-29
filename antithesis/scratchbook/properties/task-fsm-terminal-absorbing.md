# task-fsm-terminal-absorbing

## Evidence trail
- `durable/schemas/task.ex` `@terminal_statuses`; transition map. `settle_task/3` returns an already terminal task unchanged. `complete_task/2` returns a `completed` or `completing` task unchanged.
- Unit property for the transition matrix exists (`task_engine_test.exs`). `GenerationWakeWorker` guards on `status == "sleeping"` and on `sleep_until` equality (stale wake protection).
- Several paths call `Fsmx.transition_changeset(...) |> Repo.update()` on a row read earlier in the same transaction (with `FOR UPDATE` on PostgreSQL).

## Failure scenario
A path reads a task without the lock (`Repo.get!` after the children settle in `settle_task/3`), then transitions it. A concurrent writer changed it between. Needs concurrency on PostgreSQL.

## Check
Revised 2026-11-04. A poll of `tasks` misses a terminal -> running -> terminal change between two polls. Use a test-only `AFTER UPDATE` trigger on `tasks` that writes old and new `(status, attempt, updated_seq)` to an audit table. `Always` in `anytime_`: no audit row leaves a terminal status, and `attempt` and `updated_seq` never decrease.

## Open questions
- None
