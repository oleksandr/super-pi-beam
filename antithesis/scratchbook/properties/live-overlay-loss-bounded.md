# live-overlay-loss-bounded

## Evidence trail
- `DeferredFlusher.stage_deferred/5` writes a pinned ETS overlay (`cache_put(..., :pinned)`) and a pending item. A tick every 1 s calls `flush_now!/0`. On error the tick only logs.
- `Storage.commit/1` deletes a drained pending item only if its value is unchanged, so a newer stage survives.
- `terminate/2` of the flusher tries a final flush.

## Failure scenario
Database partition: flushes fail, the overlay stays pinned and shadows the database on that node. After heal, a commit from another node changed the document. The old node's pinned value still wins until its own flush overwrites the newer value with a staged older one.

## Check
Revised 2026-11-04. The earlier check (non-decreasing `seq` of `pi.usage` and `pi.agent` revisions) holds by construction, because each revision gets its `seq` at insert, and it did not test `pi.live` at all.
- `live-revision-no-regress` (anytime, SQL): within one turn, each new `pi.live` revision extends the previous one.
- `live-overlay-matches-db` (`eventually_`): `get_state` on every node returns the committed `pi.live` value, so no pinned overlay still shadows the database.
- `Sometimes`: a flush error followed by a flush success (needs a SUT log marker or a database-side observation).
- The "loss at most one flush interval" claim has no check: the workload cannot see when a kill happened.

## Instrumentation
Existing: only `Logger.error("Periodic flush failed")`. Missing: an assertion anchor at flush success after failure.

## Open questions
- Is `pi.live` cumulative within a turn? `live-revision-no-regress` depends on it.
- A SUT-side hook at flush time could record the flush window and make the loss bound checkable.
- Which documents use deferred staging? Streaming `pi.live` mainly. Shadowing a newer value is only a risk for documents with two writers.
