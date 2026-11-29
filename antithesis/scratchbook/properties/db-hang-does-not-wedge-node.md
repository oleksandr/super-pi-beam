# db-hang-does-not-wedge-node

Added 2026-11-04 by the catalog review (coverage gap: database hang, as opposed to kill).

## Evidence trail
- `env/shared.ex` `locked/2`: `Repo.transaction(fn -> pg_advisory_xact_lock; fun.() end, timeout: 120_000)`. The file operation runs inside the transaction and holds a pool connection for its whole length.
- `config/runtime.exs`: `pool_size` from `POOL_SIZE`, default 10 per node.
- `application.ex`: Horde supervisor `max_restarts: 100, max_seconds: 5`.
- `gateway/router.ex` `/ready` checks `Drain.accepting?()` only, not the database.
- `conversation/machine.ex` recovery stops with `:shutdown` when the database is unreachable, so a recovery failure does not count against the budget. Other database errors in a turn may crash the machine.

## Failure scenario
PostgreSQL hangs. Shared-workspace edits and machines hold or wait for the 10 pool connections. Ecto queue timeouts crash many machines at once; Horde restarts them; the restarts also fail. After the hang ends, the node stays degraded, or the supervisor gave up.

## Check
`eventually_`: on each node, `/ready` returns 200 and a probe turn completes within 30 s. `Sometimes`: a turn was in flight while PostgreSQL was unreachable and later completed.

## Instrumentation
Existing: none. Missing: none needed for the check. A log marker on Horde supervisor shutdown would show budget exhaustion.

## Open questions
- Do machines crash or return errors on an Ecto queue timeout?
- `/ready` does not check the database, so the probe turn is the only health signal.
