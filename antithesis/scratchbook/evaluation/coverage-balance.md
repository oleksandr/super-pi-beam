---
sut_path: /Users/oleksandr.lobunetsphysicsx.ai/Work/oleksandr/super-pi-beam
commit: b8e5bde510eda4c4d836d1998801844d9db31ad6
updated: 2026-10-30
external_references:
  - path: /Users/oleksandr.lobunetsphysicsx.ai/Documents/Main/05 - Projects/Pi-BEAM-Prototype
    why: Development history and specs. Source of claimed guarantees, consulted as leads.
---

# Lens 2: Coverage Balance

Method: each failure-prone area in `sut-analysis.md` section 5 against the catalog.

| Area (analysis section 5) | Properties | Verdict |
|---|---|---|
| 1 Recovery ignores `sleeping` | orphaned-turn-resumes-after-node-loss, provider-fault-never-wedges-turn | Covered |
| 2 Horde restart unreliable | orphaned-turn-resumes-after-node-loss, parent-wakes-when-children-settle | Covered |
| 3 Live-node test uses `Node.list` | one-turn-runner-per-conversation | Covered |
| 4 Submit is three transactions | submit-entry-and-task-atomic (added) | Gap, filled |
| 5 Volatile staged deltas | live-overlay-loss-bounded | Covered, P2 |
| 6 Doc cache best effort | doc-reads-monotonic-across-nodes | Covered |
| 7 Shared lock holds a transaction | shared-file-lock-excludes-concurrent-edits | Covered, P2 |
| 8 Idempotent submit absent | submit-idempotent-by-request-id | Covered, check first |
| 9 Test suite shape | all | n/a |

## Gaps found
1. Submit atomicity: no property. Filled with `submit-entry-and-task-atomic`.
2. Provider failure modes (5xx, truncated stream, hang): no property. Filled with `provider-fault-never-wedges-turn`.
3. Compaction concurrent with a live turn (Oban worker outside the machine): cross-cutting. Filled with `background-compaction-concurrent-with-turn` (P2).

## Balance
- Assertion types: all properties use `Always`; 14 add `Sometimes`. There are no `Reachable` anchors because the BEAM has no coverage instrumentation. Liveness is carried by `Always` in `eventually_`. This is a deliberate choice, noted in the catalog.
- Components: 17 of 24 properties concern the SUT nodes; PostgreSQL appears as a fault target in 4; the fake LLM is a measuring instrument for 6. No property targets Oban queue internals beyond schedule and wake workers.
- Over-investment: none. Cluster and recovery have the most properties, which matches the risk.
- Not covered on purpose: MCP client lifecycle (leaked clients on failed launch, doc 26 defect 4), web fetch policy (pure, has property tests), memory search (pure), TLS config (static).

## Optional features
`harness` variants, the `Memory` and `Web` plugins and the artifact store are off the default Gateway path. Not covered in the first pass.
