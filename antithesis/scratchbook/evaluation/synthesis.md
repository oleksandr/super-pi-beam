---
sut_path: /Users/oleksandr.lobunetsphysicsx.ai/Work/oleksandr/super-pi-beam
commit: 2c09e9234ceec44bece831de657193f472512a5c
updated: 2026-11-04
external_references:
  - path: /Users/oleksandr.lobunetsphysicsx.ai/Documents/Main/05 - Projects/Pi-BEAM-Prototype
    why: Development history and specs. Source of claimed guarantees, consulted as leads.
---
# Evaluation Synthesis

Single-agent evaluation (no sub-agents). Four lenses ran in order: `antithesis-fit.md`, `coverage-balance.md`, `implementability.md`, `wildcard.md`.

## Refinements (applied)

| Finding | Lens | Action |
|---|---|---|
| `submit-idempotent-by-request-id` may be an absent feature, a unit-test finding | fit | Note added to the catalog and evidence: run a deterministic test before spending a fault-injection run |
| `task-fsm-terminal-absorbing`, `event-seq-monotonic-per-watcher`, `scratch-workspace-swept-after-owner-loss` are weak fits | fit | Kept as cheap checks; P1 or P2 as cataloged; not first targets |
| `restart-limit-terminates-crash-loop` is hard to reach | implementability | Open question added: needs a custom fault or poison input |
| Hang fault differs from kill for ownership | wildcard | Variant added to `orphaned-turn-resumes-after-node-loss` evidence |
| Timers too long for a run | implementability | Listed in `deployment-topology.md` configuration |
| Provider wiring missing | implementability | Open question in `sut-analysis.md` and `deployment-topology.md` |

## Gaps (filled by targeted discovery)

| Gap | New property |
|---|---|
| Submit is three transactions | `submit-entry-and-task-atomic` (P1) |
| Provider faults | `provider-fault-never-wedges-turn` (P1) |
| Compaction worker concurrent with a live turn | `background-compaction-concurrent-with-turn` (P2) |

Three new properties are in existing categories, so no second evaluation pass is needed. Evidence files and relationships were updated.

## Biases (for the human)

1. **Several P0 properties are expected to fail.** `one-turn-runner-per-conversation` (netsplit double machine is documented as accepted), `orphaned-turn-resumes-after-node-loss` (cluster test comments confirm Horde sometimes does not restart). A failing P0 that the owners accepted as a known limit will report on every run. Decide before the first run: either record these as known failures, or define the target behavior (fencing token, lease heartbeat, autonomous resume).
2. **Liveness uses `Always` in `eventually_`.** The catalog uses `Sometimes` only to prove hard paths were reached. If you prefer `Sometimes(turn completed)` as the liveness assertion, the properties lose their failure signal: a run with no stuck turn and a run with all turns stuck can both satisfy a `Sometimes`.
3. **The fake LLM is the main instrument.** Four P0 properties use it as ground truth. It must stay simple and deterministic.
4. **Fault availability decides the value.** Without node kill and partition, six of eight P0 properties reduce to steady-state checks that the existing tests already do.

## Suspected defects found during research (unvalidated, from code reading)

These are leads. Each needs a repro before it is called a defect.

1. `sleeping` turn after machine restart is not resumed (`orphaned-turn-resumes-after-node-loss`).
2. `reconcile_on_open!` treats a partitioned owner as dead (`one-turn-runner-per-conversation`).
3. `submissions` table and `request_id` have no writer (`submit-idempotent-by-request-id`).
4. Submit writes the user entry and the task in separate transactions (`submit-entry-and-task-atomic`).
5. A hung node keeps ownership of its `running` task (`orphaned-turn-resumes-after-node-loss`).

Cheap deterministic tests can confirm 1, 3 and 4 without Antithesis.

## Next steps

1. Answer the three catalog-wide open questions (faults, fallback API, provider wiring).
2. Confirm suspected defects 1, 3 and 4 with plain ExUnit tests (hours, not runs).
3. Run `antithesis-setup` for the topology, then `antithesis-workload` for the P0 set first.

## Fresh-context review (2026-10-30)

A reviewer with no prior context checked six code claims against the snapshot. Five suspected-defect claims were confirmed (recovery ignores `sleeping`; wake worker sends no message; submit is three transactions; liveness uses `Node.list()` only; `submissions` has no writer). The "no re-execution after recovery" reading was confirmed.
One claim was wrong: the catalog said OpenAI and Anthropic providers set no timeout. They set `receive_timeout: 120_000` in `ai/providers/http.ex`. Corrected in the catalog and evidence. Seven vague invariants were tightened (orphaned turn, doc TTL, live overlay, event seq, client disconnect, gateway session). Open: `permission-gate-never-bypassed` stays ambiguous until the "mode lowered after `before_tool`" question is answered.

## Catalog review (2026-11-04)

A review against `antithesis-research` (`2026-10-30 d5d7b3b`) and commit `2c09e92` found these problems. All were applied.

| Finding | Category | Action |
|---|---|---|
| No evidence file had an investigation log; 16 tagged questions had no backing | Refinement | Logs added for every `partial` and `needs human input` tag; tags revised where the investigation changed the answer |
| Catalog and evidence Open Questions did not match (for example `orphaned-turn-resumes-after-node-loss`) | Refinement | Lists synchronized |
| `seq-commit-order-visible` cursor poll cannot see a late lower `seq` | Refinement | Check uses a test-only audit trigger; demoted to P1 because every `next_seq!` is inside a transaction |
| `live-overlay-loss-bounded` assertion did not test its property | Refinement | Two new `pi.live` checks; loss bound moved to Open Questions |
| `task-fsm-terminal-absorbing` polling misses fast flips | Refinement | Audit trigger on `tasks` |
| `scheduled-fire-exactly-once` and `doc-reads-monotonic-across-nodes` mixed safety and liveness | Refinement | Split into `scheduled-fire-at-most-once` / `scheduled-fire-eventually-runs` and `doc-reads-monotonic-per-node` / `doc-staleness-bounded-across-nodes` |
| Schedule liveness ignored the `catch_up: false` 2-minute grace window | Refinement | "Due" defined per `catch_up` |
| Scheduled runs use `restart_limit: 2` | Refinement | Cheaper crash-loop target recorded |
| Assertion table counted one `Always` per property | Refinement | Recounted (39 `Always`, 16 `Sometimes`); multi-check properties name each check |
| Provider wiring open question resolved by `SUPER_PI_OPENAI_BASE_URL` | Refinement | Removed from catalog, SUT analysis and topology; Responses API constraint added |
| Conversation tagging of provider requests was an unstated assumption | Refinement | Assumption and open question added |
| `pi.agent` tool list lost update via `MCP.Manager.declare_tools/1` | Gap | `agent-doc-tools-no-lost-update` (P1) |
| Database hang can exhaust the pool and the restart budget | Gap | `db-hang-does-not-wedge-node` (P1) |
| Rolling update with mixed versions not covered | Bias | Catalog-wide open question for the owner |

Two new properties in existing categories: no second evaluation pass needed. This review ran in one agent context; the ensemble mode in `references/property-evaluation.md` was not used.
