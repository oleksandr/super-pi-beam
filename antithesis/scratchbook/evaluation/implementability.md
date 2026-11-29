---
sut_path: /Users/oleksandr.lobunetsphysicsx.ai/Work/oleksandr/super-pi-beam
commit: b8e5bde510eda4c4d836d1998801844d9db31ad6
updated: 2026-10-30
external_references:
  - path: /Users/oleksandr.lobunetsphysicsx.ai/Documents/Main/05 - Projects/Pi-BEAM-Prototype
    why: Development history and specs. Source of claimed guarantees, consulted as leads.
---

# Lens 3: Implementability

| Property | Observable by workload? | Needs | Risk |
|---|---|---|---|
| seq-commit-order-visible | Yes, SQL | Direct PostgreSQL access | Low |
| acked-commits-survive-crash | Yes | Gateway client, SQL | Low |
| transcript-tool-pairing-wellformed | Yes, in fake LLM | Fake LLM validates `messages` | Low |
| tool-call-executes-at-most-once | Yes | Call-counting MCP server in fake-LLM container; MCP config on the agent | Medium: MCP wiring in the release |
| orphaned-turn-resumes-after-node-loss | Yes, SQL after quiet | Node kill fault; fake LLM 429 script | Medium: needs kill |
| parent-wakes-when-children-settle | Yes | Fake LLM scripts `delegate_subagent`; subagent harness enabled | Medium: child machine path, Oban `subagents` queue |
| one-turn-runner-per-conversation | Yes | Partition fault; fake LLM tags requests by conversation | Medium: conversation tag must be in the request (prompt marker) |
| scheduled-fire-exactly-once | Yes | Short cron (every minute is the minimum; use many schedules), clock fault | Medium: minute granularity limits fires per run |
| permission-gate-never-bypassed | Yes | Probe file or MCP counter | Low |
| restart-limit-terminates-crash-loop | Partly | Custom fault or poison input | High: unreachable by random kills alone |
| drain-keeps-accepted-turns | Yes | Graceful stop fault | Medium |
| cancel-settles-subtree | Yes | RPC or gateway cancel call | Low |
| gateway-session-single-conversation | Yes | Parallel clients on three nodes | Low |
| doc-reads-monotonic-across-nodes | Yes | `session.get_state` on each node | Low |
| submit-idempotent-by-request-id | Yes | RPC client with `request_id` | Low, if feature exists |
| client-disconnect-keeps-turn-durable | Yes | Client aborts | Low |
| provider-fault-never-wedges-turn | Yes | Fake LLM fault modes | Low |
| task-fsm-terminal-absorbing | Yes, SQL | Poller state | Low |
| live-overlay-loss-bounded | Partly | SQL; flush anchor is SUT-side | Medium |
| shared-file-lock-excludes-concurrent-edits | Yes | Shared volume | High: volume support unknown |
| event-seq-monotonic-per-watcher, scratch-workspace-swept-after-owner-loss, background-compaction-concurrent-with-turn, submit-entry-and-task-atomic | Yes | Small | Low |

## Cross-cutting constraints
- **Provider wiring.** The workload needs the OpenAI provider to reach the fake LLM. No environment variable exists for `openai_base_url`.
- **No Elixir SDK.** Workload-only assertions need no SUT change. Three optional SUT hooks need a wrapper over the fallback API.
- **Timing.** Default timers are long (5 s poll, 30 s drain, 60 s Gemini timeout, minute cron). Shorten them through application config for the run, or runs take too long to reach states.
- **Faults.** Kill, partition, hang and clock faults are required. Confirm with the tenant.
- **Throughput.** The global `seq` row serializes all writes. Many parallel drivers will queue on it. That is a feature for ordering bugs and a cap for throughput.
