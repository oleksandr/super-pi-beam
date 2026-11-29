# tool-call-executes-at-most-once

## Evidence trail
- Doc 26 §5a: "a resumed turn may repeat tool calls" (open point).
- Code: tools run in `SandboxRunner.start_owned` tasks from `executing_tools`. The assistant entry with the tool calls commits first, then `checkpoint_task("executing_tools")`. After a crash, `reconcile_on_open!` resets the task to `pending`, `resume_or_idle` starts it in `:preparing_request`, and `Context.derive` supplies synthetic results for calls without a stored result. A first reading shows no re-execution. The doc claim and the code reading conflict.

## Failure scenario
Two runners (see `one-turn-runner-per-conversation`) or a resume path that re-enters `executing_tools` re-run `bash` or `write`.

## Workload design
Fake LLM scripts a tool call to an MCP tool on a call-counting server. The argument carries a unique token. The server records every token. `Always(count(token) <= 1)`. `Sometimes`: a kill happened between the tool start and the result entry (the server can flag a slow tool to widen the window).

## Instrumentation
Existing: none. Optional SUT hook: log `tool_call_id` on dispatch to detect a repeat without the MCP server.

## Open questions
- Which resume path can repeat a call? `(partial: no repeat path found in machine.ex; the netsplit case in one-turn-runner-per-conversation is the likely source)`
- MCP servers are scoped per conversation since `f81cbde` (`MCP.Manager.declare_tools/1`). Does the call-counting server need registration per conversation, or can it stay `:global`?
- Resolved: MCP tool calls get no `tool_call_id`-derived idempotency key.

### Investigation Log

#### Which resume path can repeat a tool call?

- 2026-11-04. Examined: `conversation/machine.ex` `executing_tools` handlers, `pending_tool_calls` uses, `resume_or_idle/1`; `Context.derive` synthetic `missing_tool_result`.
- Found: `pending_tool_calls` lives only in machine memory and is reset on start. A resumed task starts in `:preparing_request`, and calls without a stored result get a synthetic result instead of a new run.
- Not found: a path that re-enters `executing_tools` for calls of an earlier attempt. The doc 26 claim has no matching code at `2c09e92`.
- Conclusion: `(partial)`. Two runners after a netsplit remain the likely repeat source.
