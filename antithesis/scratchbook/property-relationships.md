---
sut_path: /Users/oleksandr.lobunetsphysicsx.ai/Work/oleksandr/super-pi-beam
commit: 2c09e9234ceec44bece831de657193f472512a5c
updated: 2026-11-04
external_references:
  - path: /Users/oleksandr.lobunetsphysicsx.ai/Documents/Main/05 - Projects/Pi-BEAM-Prototype
    why: Development history and specs. Source of claimed guarantees, consulted as leads.
---

# Property Relationships

## Recovery and wake-up chain
Properties: orphaned-turn-resumes-after-node-loss, parent-wakes-when-children-settle, drain-keeps-accepted-turns, restart-limit-terminates-crash-loop, provider-fault-never-wedges-turn, db-hang-does-not-wedge-node
Notes: All depend on one mechanism: a machine must exist and must read durable state at the right moment. The suspected gap is the same in three places: a task becomes `pending` (wake job, child settle, drain handover) while no machine reads it. `orphaned-turn-resumes-after-node-loss` probably dominates the other three for the "no machine" case. `restart-limit-terminates-crash-loop` bounds the recovery loop that the others rely on. `db-hang-does-not-wedge-node` is the node-wide version: many machines fail at once on database timeouts and share the restart budget.

## Single runner and duplicate side effects
Properties: one-turn-runner-per-conversation, tool-call-executes-at-most-once, permission-gate-never-bypassed, scheduled-fire-at-most-once, submit-idempotent-by-request-id
Notes: Every property here is a different view of "an action ran twice or ran where it should not". `one-turn-runner-per-conversation` likely dominates `tool-call-executes-at-most-once` for the netsplit case. `scheduled-fire-at-most-once` and `submit-idempotent-by-request-id` are the same idea at the entry points.

## Durable ordering and survival
Properties: seq-commit-order-visible, acked-commits-survive-crash, live-overlay-loss-bounded, task-fsm-terminal-absorbing
Notes: Share `Storage.commit/1` and the global `seq` row. `seq-commit-order-visible` is the base case; the others assume it. `live-overlay-loss-bounded` and `doc-reads-monotonic-per-node` both involve the pinned ETS overlay and cache.

## Transcript well-formedness
Properties: transcript-tool-pairing-wellformed, background-compaction-concurrent-with-turn, tool-call-executes-at-most-once
Notes: One checker (fake LLM validates every request) covers the first two. A duplicate tool result is the common failure for the first and third.

## Cross-node coherence
Properties: doc-reads-monotonic-per-node, doc-staleness-bounded-across-nodes, agent-doc-tools-no-lost-update, gateway-session-single-conversation, permission-gate-never-bypassed
Notes: All depend on PubSub invalidation, TTL and PostgreSQL as the only shared truth. A stale `pi.agent` on one node links `doc-staleness-bounded-across-nodes` to `permission-gate-never-bypassed` and feeds the stale list in `agent-doc-tools-no-lost-update`. `gateway-session-single-conversation` and `agent-doc-tools-no-lost-update` both use `:global.trans`, which a partition splits.

## Client-visible request lifecycle
Properties: submit-entry-and-task-atomic, submit-idempotent-by-request-id, client-disconnect-keeps-turn-durable, acked-commits-survive-crash
Notes: Same entry path (submit, reply at turn end). A retry after a client timeout triggers both the idempotency gap and the disconnect case.

## Subtree lifecycle
Properties: cancel-settles-subtree, parent-wakes-when-children-settle
Notes: Both use `abort_task!`, `reconcile_parent_after_child_settled!` and the child machine lifecycle.

## Schedule fire
Properties: scheduled-fire-at-most-once, scheduled-fire-eventually-runs, restart-limit-terminates-crash-loop
Notes: Safety and liveness sides of one schedule run path. Scheduled runs use `restart_limit: 2` and `abandon_on_restart`, which links them to the crash-loop property.

## Weak links (listed only)
event-seq-monotonic-per-watcher, shared-file-lock-excludes-concurrent-edits, scratch-workspace-swept-after-owner-loss: low overlap with others.
