# scheduled-fire-at-most-once

Split from `scheduled-fire-exactly-once` on 2026-11-04. The safety half lives here; the liveness half is `scheduled-fire-eventually-runs`.

## Evidence trail
- `schedule.ex` moduledoc: tick inserts one run job per due row with unique key `[:schedule_id, :fire_at]`, `period: :infinity`; tick moves `next_fire_at` in the same transaction; `run/2` claims with `UPDATE ... WHERE last_fire_at IS NULL OR last_fire_at < fire_at`.
- `ScheduleTickWorker` uses `job.scheduled_at` (not wall time). `max_attempts: 1`.
- `ScheduleRunWorker`: `max_attempts: 3`.
- Doc 27 verification: "A scheduled run fires exactly one run task for a given `fire_at` with two peers up, and survives the owner node being killed". A cluster test exists (`cluster_test.exs:376`) with fixed kill points.


## Failure scenarios
- Kill between claim and `store_run` (transaction, so atomic) or between `store_run` and `start_machine`.
- Oban leader change and a duplicate tick. `Lifeline` rescue of a run job that already ran.
- Clock jump back: `floor_minute` and `next_fire_at` comparisons; `claimed_at` uses `CURRENT_TIMESTAMP` of the database.
- Webhook fires: no ordered minute; dedupe by `Idempotency-Key` unique job only. Pruned Oban jobs could allow a duplicate for webhooks.

## Check
`anytime_` SQL over `tasks` where input has `schedule_id` and `fire_at`: group, count at most 1. `Sometimes`: leader change observed (Oban `oban_peers`).

## Instrumentation
Existing: none. Optional anchor in `claim/3` when the update affects 0 rows (duplicate prevented): `Sometimes`.

## Open questions
- Does a pruned Oban job lose uniqueness for webhook fires?
- Resolved: `catch_up` can give several fires for one tick, each with its own `fire_at`, so the key `(schedule_id, fire_at)` still holds.
