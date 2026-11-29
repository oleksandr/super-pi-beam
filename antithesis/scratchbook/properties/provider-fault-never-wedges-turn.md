# provider-fault-never-wedges-turn

## Evidence trail
Found by the wildcard lens. `machine.ex` `:streaming_llm` handlers: `{:ok, msg}`, `{:retry_after, ms}` (up to 3, then `fail_task`), `{:error, reason}` (fail task, idle), `DOWN` (fail task, idle). `Machine.cancel` shuts the LLM task. Gemini client has `receive_timeout: 60_000`. Both OpenAI and Anthropic providers call `ai/providers/http.ex`, which sets `receive_timeout: 120_000`. (An earlier draft said no timeout existed; the reviewer showed that was wrong.)
Doc 24 listed unprotected hooks that could crash the machine (`before_request`, `after_run`). A raise there is a different path to a wedged or restarted machine.

## Check
Fake LLM modes: 5xx, 429 with `retry-after`, truncated SSE, TCP reset, never respond. Fault injection adds partitions between nodes and fake LLM. `eventually_`: no non-terminal root generation without a provider request in flight; machine `get_state` answers `:idle`.

## Instrumentation
Existing: none. Optional `Sometimes` in the retry cap branch.

## Retry counter
`retry_count` is a field of the machine struct. A restart during `sleeping_backoff` starts a fresh count of 3. `restart_limit` still bounds the total number of attempts.

## Check names
`no-wedged-llm-state`, `no-running-task-on-idle-machine`.

## Open questions
- The 120 s timeout is per read. Does a server that trickles bytes forever end the turn? `(partial: receive_timeout 120 s confirmed at 2c09e92; total-duration limit not found)` The fake LLM needs a trickle mode.

### Investigation Log

#### Is there a total deadline for a provider stream?

- 2026-11-04. Examined: `ai/providers/http.ex` (`@default_timeout`, `Req` options); `conversation/machine.ex` `:streaming_llm` handlers.
- Found: `receive_timeout: 120_000`, which limits the wait between reads. 429 and 529 return `{:retry_after, ms}`.
- Not found: an overall request deadline, or a `state_timeout` on `:streaming_llm`.
- Conclusion: `(partial)`. A trickle stream may run without limit; the fake LLM trickle mode tests it.
