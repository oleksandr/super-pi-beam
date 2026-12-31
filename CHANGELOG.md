# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.4.0] - 2026-12-31

### Security
- **Safe Deserialization**: Enforced `[:safe]` option in `SuperPi.CodeMode.Journal` `:erlang.binary_to_term/2` replay decoding.
- **Fail-Closed Path & Auth Hardening**:
  - Replaced leaf-only symlink check in `SuperPi.Plugins.ProtectedPaths` with bounded component-by-component canonical resolution (40-hop cap, failing closed on symlink cycles and catching symlinked parent directories).
  - Hardened `SuperPi.Plugins.Permissions` symlink loop exhaustion, `SuperPi.Auth` malformed token config, `SuperPi.Env.Workspace.offered_tools/2`, `SuperPi.Artifacts.delete/2`, `SuperPi.Env.Shared.lock_key/1`, and `SuperPi.Repo.active_repo/0` to fail closed.
  - Verified `git add` and `.env` unstage exit status in `SuperPi.Plugins.AutoCommit` before committing (including unborn `HEAD` repos).

### Added
- **Permanent TigerStyle AST Audit Suite (`SuperPi.TigerStyleAuditTest`)**: Enforces zero `String.to_atom/1`/`List.to_atom/1`, zero unsafe `:erlang.binary_to_term/1`, 100% `@enforce_keys` coverage on structs, zero implicit-`:infinity` `GenServer.stop/1`/`:gen_statem.stop/1`, zero implicit-timeout `GenServer.call/2`/`:gen_statem.call/2`, and the 70-line production function limit on every `mix test`.
- **HexDocs Guides Structure**: Streamlined `README.md` into a concise overview and organized full reference documentation into `guides/` (`interfaces.md`, `harnesses-and-plugins.md`, `configuration-and-security.md`, `deployment-and-operations.md`) with ExDoc `groups_for_extras` and `groups_for_modules`.

### Changed
- **Comprehensive Resource, Concurrency & Timeout Bounds**:
  - Bounded `Conversation.Machine` `:after_run` continuations, turn steps, tool calls per turn, steer/deferred write queues, and `:awaiting_children` polling.
  - Bounded `StreamNormalizer` line/stream buffers and `parse_partial_json` size; bounded `CommandRunner.Default` output bytes, `Env.Local` file reads & directory walk depth, `SandboxRunner` spill disk size & process-tree kill depth, `InlineBash` expansions, `Plugins.Hooks` timeouts & file size, `Plugins.Subagent` per-call fan-out, and `Plugins.Todo` list size.
  - Bounded `MCP.Transport.Stdio` `:noeol` line accumulation, `MCP.Client` pagination/pending/waiters, `MCP.HTTPPlug` batch/body limits, `MCP.Transport.StreamableHTTP` supervised tasks, `ACP.Server` sessions/pending maps, `RPC.Server` client concurrency/line buffers, `DeferredFlusher` pending ETS, `UI.Pending` ETS, and `UI.Broker` timeout ceiling.
  - Added explicit `Oban.Worker.timeout/1` callbacks across all Oban workers and bounded recursion/cycle guards across `Durable.Context`, `Durable.Doc`, `Durable.TaskEngine`, `Memory`, `Discovery`, and `Web.Fetch`.
- **Hot-Path Performance & BEAM Sympathy**:
  - Buffered `Durable.Doc` transaction cache writes until DB commit (eliminating dirty uncommitted reads while preserving read-your-own-writes), skipped `reconstruct_doc_value` on `"latest"` writes, and queried the latest checkpoint base (`LIMIT 1`).
  - Eliminated N+1 DB queries in `Schedule.settle_runs/0` and `Memory.free_slug/2`, fixed exponential `O(2^d)` nested table traversal in `Web.Extract`, stopped copying full `%Machine{}` structs into tool tasks, replaced `:ets.tab2list/1` in `MCP.Manager`, and switched `OpenAI.Auth` ETS to `:protected`.
  - Migrated remaining non-pretty `Jason.encode` calls to Elixir stdlib `JSON.encode!/1`, set `line_length: 100` in `.formatter.exs`, and decomposed all logic functions > 70 lines and top Credo complexity hotspots.

### Fixed
- Fixed livelocking `Gateway.AGUI.collect_batch/2` and per-event resetting SSE timeouts in `Gateway.AGUI` and `Gateway.Router` by switching to monotonic deadlines.
- Fixed UTF-8 mid-codepoint truncation in `SubagentWorker.truncate/1`, idle `FileLock` GenServer leaks, uncancelled `RegistryWatch` timers, SQLite bind-parameter overflow in `Gateway.Sessions.prune/0`, and non-integer guard bugs in `AI.Retry` and `Memory.Search`.
- Added paired Ecto changeset invariants across `Document`, `DocumentRevision`, `Task`, `Submission`, `Memory`, `MemoryLink`, and `Entry`.

## [0.3.0] - 2026-12-30

### Security
- **Zero-CVE Dependencies**: Upgraded `db_connection` (`2.10.3`), `decimal` (`3.2.1`), `hpax` (`1.1.1`), `mint` (`1.12.2`), `plug` (`1.21.0`), `postgrex` (`0.23.1`), and `telemetry` (`1.4.3`), eliminating all reported Hex security advisories.
- **Eliminated Dynamic Atom Creation**: Removed `String.to_atom/1` in `SuperPi.CLI` and `SuperPi.Telemetry`.

### Changed
- **Elixir Stdlib `JSON` Migration**: Migrated standard JSON encode/decode calls and `Plug.Parsers` JSON decoding across 39 modules and all examples to Elixir 1.18+ stdlib `JSON`.
- **Performance & Memory Bounds**:
  - Moved `SuperPi.AI.Providers.OpenAI.Auth` token cache reads to a read-concurrent, bounded/evicting ETS table with finite call/process timeouts.
  - Replaced `O(n²)` full-buffer SSE re-scanning in `SuperPi.MCP.Transport.StreamableHTTP` with `O(n)` incremental chunk parsing, bounded SSE buffer caps, finite idle timeouts, and supervised background tasks.
  - Eliminated `O(n²)` list appends (`acc ++ [item]`) inside `Enum.reduce` hot paths across `Durable.Context`, `Discovery`, `Memory.Index`, `Plugins.Rules`, and `Plugins.Web`.
  - Replaced `:ets.tab2list` sweeps in `Event.Replay` with selective `:ets.select` + global conversation cap, and added an unpinned entry cap in `Durable.Doc` ETS cache.
- **TigerStyle Safety, Contracts & Maintainability**:
  - Replaced `:infinity` timeout/lock fallbacks in `SubagentWorker`, `CommandRunner.Default`, `Gateway.Router`, and `MCP.Manager` with explicit bounds.
  - Added `@enforce_keys` to core structs (`Conversation.Machine`, `StreamNormalizer`, `Event`, `Event.Buffer`, `Event.Renderer.AGUI`, `MCP.Client`, `MCP.Transport.StreamableHTTP`, `ACP.Server`, `RPC.Server`) and `Keyword.validate!/2` to `ACP.Server` and `RPC.Server`.
  - Decomposed oversized functions in `StreamNormalizer`, `Tools`, `Durable.TaskEngine`, `Gateway.Router`, `Conversation.Machine`, and `AI.GeminiClient` (0 `credo --strict` issues across refactored modules) with explicit `invariant!/2` checks and 15 new `StreamData` property tests.

### Fixed
- **Unicode Stdio under C Locale**: Enabled `:unicode` encoding on `:standard_io` in `MCP.Server.run_stdio/0`, fixed Linux `LC_ALL=C` argv double-encoding in `ACPStdioTest`, and added C-locale stdio Unicode tests for ACP, MCP, and RPC.
- **Examples**: Fixed interleaved notification framing in `examples/rpc_showcase_client.exs` and JSON-RPC error/timeout handling in `examples/acp_client.exs`.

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
