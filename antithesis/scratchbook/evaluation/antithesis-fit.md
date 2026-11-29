---
sut_path: /Users/oleksandr.lobunetsphysicsx.ai/Work/oleksandr/super-pi-beam
commit: b8e5bde510eda4c4d836d1998801844d9db31ad6
updated: 2026-10-30
external_references:
  - path: /Users/oleksandr.lobunetsphysicsx.ai/Documents/Main/05 - Projects/Pi-BEAM-Prototype
    why: Development history and specs. Source of claimed guarantees, consulted as leads.
---

# Lens 1: Antithesis Fit

Question: does each property need a state space that a deterministic test cannot reach?

## Strong fit
- `one-turn-runner-per-conversation`, `orphaned-turn-resumes-after-node-loss`, `parent-wakes-when-children-settle`, `scheduled-fire-exactly-once`, `acked-commits-survive-crash`, `drain-keeps-accepted-turns`, `doc-reads-monotonic-across-nodes`, `gateway-session-single-conversation`. They need partitions, kills, hangs or clock jumps at random points. The repo's cluster tests use fixed kill points and no network faults.
- `tool-call-executes-at-most-once`, `transcript-tool-pairing-wellformed`: the kill window between assistant entry, tool run and result entry is narrow. Random timing finds it.

## Weak fit (unit or integration territory)
- `submit-idempotent-by-request-id`: appears to be an absent feature. A deterministic test settles it. Do that first.
- `event-seq-monotonic-per-watcher`: in-process; REQ-PBT-07 covers it.
- `scratch-workspace-swept-after-owner-loss`: a single kill plus a directory check. Cheap but low value for Antithesis.
- `task-fsm-terminal-absorbing`: transition matrix has a unit property. Keep only as a cheap `anytime_` guard under concurrency.
- `restart-limit-terminates-crash-loop`: fit is good but reachability is poor (see implementability).
- `seq-commit-order-visible`: fit is fine (hangs between `next_seq!` and commit). Probability of a bug is low because PostgreSQL row locks hold until commit. Keep: the workload check is cheap and the property is the base for others.

## Underestimated value
- `permission-gate-never-bypassed`: the pure decision has a property test. The cache and configure interleavings are not covered. Priority P1 stays; raise to P0 if the answer to "mode lowered after `before_tool`" is that it matters.

## Assertion type mismatch
- None found. `Sometimes` anchors need the fault to happen in a window; `Sometimes(turn completed with attempt >= 1)` is likely under node kill with slow fake-LLM replies (the repo's cluster test uses 4 s delays for this reason).

## Biases
- None.
