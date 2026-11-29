# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.2.0] - 2026-11-29

### Added
- **Composable Profiles, Coding Workflows & Multi-Root Workspaces**:
  - Decoupled composable profiles and coding workflow modes from harness core, with `Assistant` composing `Profiles` as a non-coding example.
  - Chat approvals, multi-root workspace support, and `git_inspect` permission namespacing.
  - Richer AG-UI terminal client example and interface overview in README.
- **Durable Invariant Checker & Runtime Seams**:
  - `SuperPi.Durable` invariant checker, test helper, and optional Oban verification job.
  - Injectable `Clock`, `Id`, `CommandRunner`, and `Membership` seams for deterministic testing and runtime overrides.
- **Host Testing Kit (`SuperPi.Testing`)**:
  - Public `HarnessCase` test kit under `lib/super_pi/testing` with event/span capture helpers, fake LLM wire-format fault server, ledger tool, and contract/fault-injection/cluster-fault test tiers.

### Changed
- **Performance**:
  - Removed artificial machine startup sleep, bounded event subscribers, and pruned unnecessary context reads.
  - `DeferredFlusher` skips empty flushes and drains only the committing conversation.

### Fixed
- **Durability, Machine & Cluster Reliability**:
  - Fenced task writes with database-time leases, made submissions idempotent with deadlines and single-transaction turn placement, and resumed sleeping backoff turns after node loss.
  - Isolated extension hook failures, moved conversation machines to their own supervision subtree, ran blocking hooks outside the machine process, and deferred writes during tool calls.
  - Settled lost subagent child turns safely, guarded rollbacks and sequence checks, placed each conversation on a single cluster node with bounded `start_child`, and re-armed backoff wakes.
  - Added transient AI provider retries with jittered backoff and call deadlines.
- **Security & Isolation**:
  - Refused `git_inspect` reads outside the work tree and neutralised git filter drivers.
  - Namespaced `git_inspect` and `bash` approvals, kept trusted folders out of discovery, refused undeclared profile modes, gated discovered profiles, and capped remote session attachment modes.
  - Ignored dead askers when answering pending UI requests and broke compile-time dependency cycles via `PluginTools`.

## [0.1.0] - 2026-11-05

### Added
- **Unified Always-Durable Engine (`SuperPi.Durable`)**:
  - SQLite WAL mode and PostgreSQL backend support with automatic schema migrations.
  - Core persistence tables: conversations, entries, tasks, submissions, documents, and revisions with monotonic sequencing.
  - Scoped documents (`pi.agent`, `pi.provider`, `pi.live`, `pi.inbox`, `pi.usage`) with JSONPatch operational deltas.
  - `DeferredFlusher` with ETS staging and lazy database flush.
- **Two-Tier State Machines & Queue Execution**:
  - `SuperPi.Conversation.Machine`: `:gen_statem` turn coordinator with postponement queueing and mid-batch steer preemption.
  - `SuperPi.Durable.TaskEngine`: `Fsmx` atomic task lifecycle transitions.
  - Persistent Oban background queues for retry, compaction, verification, subagents, and schedules.
- **Context Derivation**:
  - Normative 10-rule context derivation with fork ancestry walking, non-destructive editing (`omit`, `replace`), and prompt cache warming.
- **4-Layer Crash-Immune Tool Execution**:
  - Layer 1: Unlinked supervisor tasks with heap size limits.
  - Layer 2: Streaming OS process execution via Exile.
  - Layer 3: Advisory file locking per `{env_id, canonical_path}`.
  - Layer 4: Standard built-in tools (`read`, `write`, `edit`, `bash`, `grep`, `find`, `ls`, `tool_search`) with structured output channels.
- **Multi-Interface Support**:
  - Terminal interactive ANSI UI built on `Owl`.
  - JSON-RPC 2.0 server with `K = 2` ack-clocked backpressure.
  - OpenAI-compatible SSE gateway, ACP (Agent Client Protocol), and AG-UI renderers.
- **Package Release**:
  - Initial publication of `:super_pi` on [Hex.pm](https://hex.pm/packages/super_pi).
