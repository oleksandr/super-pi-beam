# permission-gate-never-bypassed

## Evidence trail
- `plugins/permissions.ex`: `@mode_rank` (`plan` 0, `accept-edits` 1, `auto` 2); `clamp_mode/1`, `apply_remote_mode/2`, `remote_mode/1`. Decision is a pure function of `(effects, mode, policy)` and is monotone (`properties/tool_effects_properties_test.exs`).
- Doc 27 defects D1 to D4 (permission gaps in harnesses): interactive harness without a gate, planner without `Permissions`, CLI overwriting tools, hard-coded tool lists. Some were fixed later; each was a boundary hole.
- Doc 26 §2.2 item 1: handoff children had no mode, workspace or owner and ran in `auto`.
- `before_tool` runs in the machine before the sandbox task starts. The mode is read from `pi.agent`, which another node may have cached (see `doc-staleness-bounded-across-nodes`).

## Failure scenario
A mode drop (`session.configure`) interleaves with a dispatch. A resumed turn after failover reads a cached older `pi.agent`. A subagent or handoff child inherits no ceiling.

## Workload design
Remote caller through the gateway (default `accept-edits`). Fake LLM asks for `bash` and `write`. Effects observed through a probe file written by the command and the call-counting tool server. `Always`: no `exec` effect while mode < `auto`.

## Instrumentation
Existing: none. Optional SUT hook before `SandboxRunner.start_owned`: `Always(rank(tool effects) <= rank(mode))`.

## Open questions
- Is "allowed at `before_tool`, mode lowered before execution" a violation? `(needs human input)`

### Investigation Log

#### Is a tool allowed at `before_tool` that runs after a mode drop a violation?

- 2026-11-04. Examined: `conversation/machine.ex` `executing_tools` (`Extension.run_before_tool` before `wrap_tool` and `SandboxRunner`); `plugins/permissions.ex`.
- Found: the permission decision runs once, in the machine, before the tool task starts. Nothing re-checks the mode when the task begins or while it runs.
- Not found: a requirement that says whether the decision time or the execution time is the reference point.
- Conclusion: `(needs human input)`. If execution time counts, the property fails by design for any mode drop during a tool run.
