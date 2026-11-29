# transcript-tool-pairing-wellformed

## Evidence trail
- Comment at `machine.ex` `record_skipped_results`: "Every tool call of a stored assistant entry needs a result before the next user entry, or the provider refuses the whole history (Anthropic and OpenAI return 400)."
- `Context.derive` (`durable/context.ex:278-308`) fills a missing result with `missing_tool_result/1` and drops stray results.
- Paths that write results: `finish_tool` (normal), the `DOWN` handler (tool crash), `record_skipped_results` (steer, cancel), steer mid-batch, compaction cut points (REQ-PBT-06 unit property).

## Failure scenario
Kill between the assistant entry commit and the last tool result. Resume derives context with a synthetic result. Later a late real result entry is also appended (two runners) or `cancel` adds a skipped result for a call that also finished. The history has two results for one call id. Providers refuse it forever.

## Workload design
The fake LLM validates the `messages` array of every request: pairing, uniqueness, adjacency. It reports `Always(valid)` per request, with the conversation tag.

## Instrumentation
Existing: none. Missing: none needed.

## Open questions
- Does `Context.derive` handle two results for one id (it uses `Map.new` over results, so one wins silently)? That hides duplicates in the derived context but not in stored entries. The workload should also check stored entries when the conversation is idle.
