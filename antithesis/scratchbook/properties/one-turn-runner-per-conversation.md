# one-turn-runner-per-conversation

## Evidence trail
- REQ-CLU-02 (at most one machine per conversation), REQ-CLU-04 (reset only tasks of dead owners).
- `locator.ex` moduledoc: "A netsplit can briefly allow two machines for one conversation. Horde removes one when the nodes reconnect. Task rows carry the owner node, so the survivor does not reset a live task."
- `TaskEngine.reconcile_on_open!/1` rejects tasks where `owner_node != self and owner in Node.list()`. A partitioned owner is not in `Node.list()`, so it counts as gone.
- `start_task/1` locks the row but records `owner_node` as the new claimer with no check of the previous owner.
- Doc 26 §5a admits the netsplit double machine.

## Failure scenario
Partition between node A (runs the turn) and nodes B, C. All reach PostgreSQL. Horde on B/C starts a second machine. It resets A's running task to `pending` (A not in `Node.list()`), starts it, runs the turn again. A continues. Both call tools and append entries.

## Expected result
This property will likely fail. That finding decides whether a fencing token or a lease with heartbeat is needed.

## Workload design
Fake LLM tags each request with the conversation id (header from the prompt) and counts in-flight requests per tag. `Always(in_flight <= 1)`. SQL: at most one `running` root generation per conversation. Count assistant entries per user entry.

## Instrumentation
Existing: none. SUT hook (optional): before each tool run, `Always(Locator.whereis(conv) == self())`.

## Open questions
- Accepted limit or defect? `(needs human input)`
- Resolved: no other fence exists; `entries` has no unique key on `(conversation, turn)`.
- Provider requests carry no conversation id. Can the workload plant the tag in child conversations that subagents create?
- Can a background scheduled run and a user turn both be `running` on one conversation by design? If yes, `one-running-root-task` must count user turns only.

## Check names
`one-in-flight-provider-request`, `one-running-root-task`, `one-reply-per-user-entry`.

### Investigation Log

#### Is brief double execution after a netsplit an accepted limit?

- 2026-11-04. Examined: `conversation/locator.ex` moduledoc; `owned_by_other_live_node?/1`; doc 26 §5a.
- Found: the moduledoc states "A netsplit can briefly allow two machines for one conversation". Doc 26 lists it as an open point. No fencing token or lease exists in code.
- Not found: a decision that accepts or rejects double execution, or a bound on "briefly".
- Conclusion: `(needs human input)`. Record as a known failure, or define the fence before the first run.
