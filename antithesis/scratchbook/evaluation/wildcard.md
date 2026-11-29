---
sut_path: /Users/oleksandr.lobunetsphysicsx.ai/Work/oleksandr/super-pi-beam
commit: b8e5bde510eda4c4d836d1998801844d9db31ad6
updated: 2026-10-30
external_references:
  - path: /Users/oleksandr.lobunetsphysicsx.ai/Documents/Main/05 - Projects/Pi-BEAM-Prototype
    why: Development history and specs. Source of claimed guarantees, consulted as leads.
---

# Lens 4: Wildcard

Looks for angles the other lenses missed.

## Findings
1. **Provider failure modes** (5xx, truncated SSE, reset, hang). No focus covers the LLM as a faulty dependency. Added `provider-fault-never-wedges-turn`. Providers set a 120 s per-read timeout, so the property targets trickle and truncated streams, not silent hangs.
2. **A pending task with no machine is silent.** Three different paths create it (wake job, child settle, drain). The catalog covers each, and `property-relationships.md` groups them. A single SUT-side `Always` would cover all three: "a root generation task that is `pending` for longer than N seconds while its conversation machine is `:idle`" (an anchor in the machine's idle state check). Not added as a property because it is an implementation of the same liveness claim.
3. **Entries written after the machine was told to stop.** Entries appended from `handle_event(:enter, :idle)` side effects (`cleanup_scratch`, `settle_subagent_task`) run in the machine process; a kill in the middle leaves a child task unsettled. Covered by `parent-wakes-when-children-settle`.
4. **Unbounded growth.** `gateway_sessions` is pruned to a limit (100 000). `document_revisions` for `latest` policy keep two revisions. `entries` grow forever by design. Resource exhaustion is not a good fit here: the limits are enforced in SQL and covered by unit tests.
5. **The fake LLM as ground truth.** Properties 3, 4 and 5 in the catalog depend on the fake LLM seeing every request. This makes the fake LLM a single point of measurement. Its own correctness must be simple and deterministic.
6. **Time.** `owner_node` leases have no expiry or heartbeat, so liveness of the owner is judged by distribution connectivity only. Clock faults do not affect that, but a node hang does: a hung node stays in `Node.list()` and keeps ownership of its `running` task, so the survivors never reset it. A turn on a hung node waits until the node returns. Not a property yet: it is `orphaned-turn-resumes-after-node-loss` with a hang fault instead of a kill. Added as a fault variant to that property's workload design.

## Missing concept
Fencing. No property in the catalog could pass by design if the system had a monotonic fencing token per conversation machine. The catalog tests the consequence (`one-turn-runner-per-conversation`). A design decision about fencing would change several properties.
