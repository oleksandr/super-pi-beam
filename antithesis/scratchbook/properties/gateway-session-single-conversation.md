# gateway-session-single-conversation

## Evidence trail
- `gateway/sessions.ex`: table `gateway_sessions`, unique `(principal, session_id)`. `create/3` makes a conversation first, then `insert_all ... on_conflict: :nothing, returning: [:id]`. If no row was inserted, it deletes its own conversation and returns the winner's.
- REQ-PG-05. A cluster test exists for sessions across a restart (`gateway_sessions_test.exs`) on one node.

## Failure scenario
Kill between conversation creation and the insert: orphan conversation (no row points to it). Kill between insert and the loser's delete is harmless for the winner but leaks the loser's conversation. The loser deletes a conversation row: if its machine started, a running machine points at a deleted row.

## Check
N parallel first requests with one session id through three nodes. `gateway_sessions` has one row for the key. All replies are stored under that conversation. Count conversations created by the run: orphans reported as an `Always` over "no conversation without a session row and without entries after quiet".

## Instrumentation
Existing: none. Missing: none needed.

## Open questions
- None. Resolved 2026-11-04; see the investigation log.

## Check names
`one-session-row`, `no-orphan-conversation`.

### Investigation Log

#### Does `create_fun` start a machine?

- 2026-11-04. Examined: `gateway/router.ex` `resolve_conversation/2` and `new_conversation/1`; `gateway/sessions.ex` `create/3`.
- Found: `create_fun` is `new_conversation/1`, which calls `Storage.create_conversation!` only. The machine starts later, after `fetch_or_create` returns the winner's id, so the loser's conversation never has a machine. The router wraps the call in `:global.trans` on the session key; the comment says it only avoids a duplicate on one node, and the database unique key decides across nodes.
- Not found: nothing open.
- Conclusion: resolved. The loser's delete cannot race a started machine.
