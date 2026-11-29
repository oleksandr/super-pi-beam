# background-compaction-concurrent-with-turn

## Evidence trail
Found by the coverage-balance lens (cross-cutting: compaction plus tool batches plus Oban). `compaction.ex` `find_safe_cut_point/2` walks back by tokens and calls `rewind_before_tool_sequence` when the cut lands on a tool entry. `check_policy/1` enqueues `CompactionWorker` (unique 60 s per conversation). The worker calls `Compaction.compact!(conv, :background)` outside the machine. The machine postpones its own `compact` until `:idle` precisely because a mid-turn cut could split a pair.

## Failure scenario
Worker reads `entries` while the machine appends the assistant entry and results. The cut lands inside the batch window.

## Check
Run with a low `background_tokens`. The fake LLM pairing validator from `transcript-tool-pairing-wellformed` flags any bad request.

## Instrumentation
Existing: none.

## Open questions
- Whether the unique key (60 s) or the policy check prevents a background job during a live turn.
