# seq-commit-order-visible

## Evidence trail
- `Storage.next_seq!/0` (`durable/storage.ex`): one upsert on `record_ids('global_seq')`. The row lock lasts until commit, so concurrent writers serialize and `seq` order should equal commit order. Docs 24 and 26 list the earlier seq-collision defect (deferred drain and the caller's write shared one seq) as fixed. The fix gives drained documents their own `seq`.
- `Storage.commit/1` reads the pending ETS table with `tab2list` before the transaction, allocates `drain_seq` then `seq`, and writes drained documents under `drain_seq`.
- Consumers that assume order: `session.watch` (ack-clocked), AG-UI snapshot and delta, `snapshot_as_of`, fork cut points.

## Code paths
`durable/storage.ex:24-95`, `durable/doc.ex` `put_doc/6`, `durable/deferred_flusher.ex`.

## Failure scenario
A transaction gets `seq = 10`, stalls (node pause, PostgreSQL hang). Another gets 11 and commits. A watcher advances its cursor to 11. Transaction 10 commits. The watcher never delivers 10. This needs the row lock not to hold until commit. SQLite uses `BEGIN IMMEDIATE`; PostgreSQL relies on the row lock.

## Workload-only check
A cursor poll (`WHERE seq > $cursor`) cannot detect the failure: a late row with a lower `seq` never matches the query. Use a test-only `AFTER INSERT` trigger on `entries` and `document_revisions` that writes `(seq, transaction id, clock_timestamp())` to an audit table. The `anytime_` check reads the audit table in commit order and asserts `seq` never decreases (`seq-commit-order`). A second check asserts no `seq` value appears twice across both tables (`seq-globally-unique`). The per-conversation unique index on `entries` already rejects part of the duplicates.

## Priority note (2026-11-04)
Demoted from P0 to P1. Every `next_seq!` call is inside a transaction (`durable/storage.ex` in `commit/1`, `durable/task_engine.ex` in `tx/1`), so with one PostgreSQL the row lock serializes all writers until commit. The property is a cheap regression guard.

## Instrumentation
Existing: none. Missing: none needed. A SUT hook is not required because the database shows the order.

## Open questions
- Can the trigger record true commit order? `txid_current()` gives start order. A commit-order key may need `track_commit_timestamp = on`.
- Is the order also safe when `Repo.transaction` retries after a serialization or deadlock error? PostgreSQL default isolation is read committed; no retry loop was found.
