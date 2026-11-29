# drain-keeps-accepted-turns

## Evidence trail
- REQ-CLU-07, `drain.ex`: `prep_stop` runs `Drain.drain/0`. `stop_accepting` sets a `persistent_term`. Gateway returns 503; RPC refuses `session.open` and `session.submit`. Drain waits up to 30 s for machines whose state is not `:idle`.
- `busy?/1` calls `:gen_statem.call(pid, :get_state, 1_000)`. A timeout counts as busy.

## Failure scenario
A request passes the `accepting?` check, then SIGTERM arrives, then the machine starts the turn on a stopping node. Or the drain timeout hits and the turn is "resumed elsewhere" only if Horde restarts the machine (see `orphaned-turn-resumes-after-node-loss`).

## Check
Workload sends SIGTERM (graceful node termination fault), keeps submitting through all nodes, records 2xx and 503. `Always`: no 2xx after the first 503 from `/ready` on that node; all accepted turns terminal at quiescence.

## Instrumentation
Existing: none. Missing: none needed.

## Open questions
- RPC and MCP paths: do all entry points check `Drain.accepting?`? Only gateway and RPC were seen.
