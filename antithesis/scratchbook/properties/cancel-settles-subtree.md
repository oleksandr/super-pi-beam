# cancel-settles-subtree

## Evidence trail
- Doc 26 §2.2 item 5 (past defect): subagent killed by `Task.async_stream` left its task `running`. Doc 27 Part 4 item 4: `session.cancel` aborts the subtree.
- `machine.ex` `:cancel` handler: collects `live_children` of kind `pi.subagent`, calls `TaskEngine.cancel_task` (aborts children bottom-up), then `stop_subagents(children)`.
- `TaskEngine.settle_task/3` aborts live children first.

## Failure scenario
Cancel arrives while a child is settling or while the child's node is partitioned. The child machine keeps issuing provider requests.

## Check
After cancel and a grace period: all descendant tasks terminal; the fake LLM sees no request tagged with a child conversation.

## Instrumentation
Existing: none. Missing: none needed.

## Open questions
- `stop_subagents` for a child on another node: works through the Horde pid, not tested under partition.
