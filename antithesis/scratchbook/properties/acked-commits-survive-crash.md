# acked-commits-survive-crash

## Evidence trail
- REQ-DUR-01..05 (doc 10): all commits durable; deferred deltas flush within 1 s or with the next commit.
- Deferred ETS staging is volatile by design. Entries and tasks go through `Storage.commit/1`.

## Code paths
`conversation/machine.ex` (assistant entry append before `settling_run`, `complete_run`), `gateway/router.ex` (non-stream and SSE reply), `durable/storage.ex` `commit/1` rescue and catch branches (cache cleanup only, then re-raise).

## Failure scenario
Gateway replies to the client before the assistant entry or task completion commits, then the node dies. The client holds an answer that the database does not have. A fork or later context misses it.

## Workload design
Non-stream requests tagged with a nonce in the prompt. The fake LLM returns the nonce. Workload records `(conversation, nonce, answer)` on 2xx. `finally_` queries `entries` for an assistant entry with that text. For SSE, count only the final chunk as acked.

## Instrumentation
Existing: none. Missing: none needed (workload-only).

## Open questions
- Does the gateway reply after `complete_task` or right after the assistant entry? Determines whether "acked" means entry stored or task completed.
- PostgreSQL kill and data volume: the property assumes PostgreSQL itself is durable.
