# restart-limit-terminates-crash-loop

## Evidence trail
- REQ-FSM-05. `reconcile_on_open!` bumps `attempt` and fails the task when `attempt > restart_limit` (default 5), or cancels it when `abandon_on_restart`.
- `application.ex`: Horde supervisor `max_restarts: 100, max_seconds: 5` with comment "one conversation that crashes at start must not exhaust it for the others".
- Recovery failure stops with a `:shutdown` reason so the supervisor does not restart it.
- Unit property exists for `reconcile_on_open!` (`task_engine_test.exs`).

## Failure scenario
A conversation crashes its machine on every resume. Without the limit, Horde restarts it forever and burns the shared budget.

## Check
SQL: `attempt <= restart_limit + 1` for all tasks; tasks over the limit are `failed`. `Sometimes(restart_limit_exceeded exists)`.

## Open questions
- Reachability for user turns (limit 5): random kills rarely hit one conversation six times. A custom fault script or a poison response is needed. `(partial: catch_up schedules reach the limit after 3 attempts; no poison input for user turns found)`

## Check names
`attempt-within-limit` and `over-limit-is-failed`.

### Investigation Log

#### How to make the crash loop reachable?

- 2026-11-04. Examined: `durable/task_engine.ex` `create_task` options and `reconcile_on_open!`; `schedule.ex` run creation.
- Found: `restart_limit` is per task (default 5). Scheduled runs use `restart_limit: 2` and `abandon_on_restart: not s.catch_up`. Recovery cancels an `abandon_on_restart` task at its first restart, so only `catch_up: true` schedule runs climb to the limit, after 3 attempts.
- Not found: a scripted provider response or extension input that makes the machine crash on every resume.
- Conclusion: `(partial)`. Target `catch_up: true` schedules first. A poison input for user turns stays open.
