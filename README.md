# Super-Pi-BEAM

[![Hex.pm](https://img.shields.io/hexpm/v/super_pi.svg)](https://hex.pm/packages/super_pi)
[![Hex Docs](https://img.shields.io/badge/hex-docs-lightgreen.svg)](https://hexdocs.pm/super_pi/)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](https://opensource.org/licenses/MIT)

**Super-Pi-BEAM** is a durable, crash-resilient agent framework built natively on **Erlang/OTP 28** and **Elixir 1.20**.

It turns LLM agent loops into supervised, persisted OTP state machines backed by SQLite (single-node default) or PostgreSQL (multi-node cluster)—exposing the exact same agent harness simultaneously over an OpenAI-compatible HTTP gateway, AG-UI, ACP (Zed/JetBrains), MCP, JSON-RPC 2.0, and the CLI.

---

## Why Super-Pi-BEAM?

Most agent frameworks run tool loops in fragile, single-process memory. When a tool OOMs, a client disconnects, a provider rate-limits, or a node restarts, the turn is lost or left with corrupted tool-call history.

Super-Pi-BEAM solves this with the BEAM VM and an always-durable core:

- **Always Durable & Crash-Resilient**: Every conversation, entry, task transition (`Fsmx`), and scoped document (`Jsonpatch` deltas with `asOf` fork rewind) is committed atomically with a monotonic `seq`. Orphaned turns resume cleanly after crashes or node failover via `Oban` and fenced leases.
- **4-Layer Crash-Immune Tool Sandboxing**: Tools execute in unlinked `Task.Supervisor` processes with `:max_heap_size` kill bounds, streaming OS execution (`Exile`) with automatic 4 MiB spill-to-disk, per-path advisory file locks (`FileLock`), and deterministic Codemode replay.
- **One Typed Event Stream, Every Interface**: Build your agent harness once (`SuperPi.Harness`) and drive it from OpenCode, Zed, JetBrains, web front ends (AG-UI), MCP hosts, JSON-RPC clients, or the terminal without rewriting glue code.
- **Human-in-the-Loop Without Blocking**: Permission prompts and questionnaires travel over `:pg` as typed events (`permission_request`, `ui_request`) while the conversation `:gen_statem` stays responsive to `cancel`, `steer`, and `compact`.

---

## Quick Start

### 1. Try It Locally (CLI or HTTP Gateway)

Requires Erlang/OTP 28 and Elixir 1.20 (pinned in `mise.toml`):

```bash
# Fetch dependencies and compile
make build

# Run the unit & property-based test suite
make test

# Configure any supported provider (Gemini, Anthropic, or OpenAI)
export GEMINI_API_KEY=...

# Run a single prompt or start an interactive chat
bin/super-pi run "explain mix.exs"
bin/super-pi chat

# Or start the OpenAI-compatible + AG-UI + MCP HTTP gateway on port 4000
bin/super-pi gateway 4000
```

### 2. Use as an Elixir / Hex Library

Add `super_pi` to your `mix.exs` dependencies:

```elixir
def deps do
  [
    {:super_pi, "~> 0.3.0"}
  ]
end
```

---

## Built-in Harnesses & Interfaces

### Built-in Harnesses

| Harness | Purpose |
| :--- | :--- |
| `super-pi-code` | Full repository coding agent with rules, skills, hooks, permissions, and git checkpoints |
| `super-pi-assistant` | Interactive assistant with web access and external tools, no local filesystem |
| `super-pi-librarian` | Autonomous background agent with durable cross-session memory |
| `super-pi-planner` | Read-only planning and architecture harness (cannot write or mutate files) |

### Supported Interfaces

| Interface | Use it to | Example client | Command |
| :--- | :--- | :--- | :--- |
| **OpenAI Gateway** | Run the full agent loop behind an OpenAI-compatible `/v1` API | OpenCode, AI SDK, LiteLLM, `curl` | `bin/super-pi gateway 4000` |
| **AG-UI** | Stream text, tool calls, live state, and approval prompts to web UIs | CopilotKit, `@ag-ui/client` | `bin/super-pi gateway 4000` |
| **ACP** | Run the agent natively inside an IDE | Zed, JetBrains | `bin/super-pi acp` |
| **MCP** | Expose Super-Pi's sandboxed tools to another agent | OpenCode, Claude Code, MCP hosts | `bin/super-pi mcp` or `POST /mcp` |
| **JSON-RPC 2.0** | Build custom TUIs or clients with ack-clocked backpressure (`K = 2`) | `examples/rpc_showcase_client.exs` | `bin/super-pi rpc` |
| **Terminal** | Interactive REPL or scriptable single-prompt execution | Shell / CI pipes | `bin/super-pi chat` / `run` |

---

## Key Features

- **Pluggable Harnesses & 12-Hook Extension Pipeline**: Compose declarative plugins (`on_input`, `before_request`, `before_tool`, `wrap_tool`, `after_tool`, `after_run`, etc.) with strict contracts and capability blocks (**Web access**, **Durable Memory**, **Cron/Webhook Scheduler**, and **Non-blocking Subagent Delegation**).
- **Normative 10-Rule Context Derivation**: Walks fork ancestry (`libgraph`), applies non-destructive `ContextEdit` operations, and keeps provider prompt caches warm across compactions.
- **Multi-Provider Streaming**: Built-in Anthropic, OpenAI (including command-backed auth tokens), Google Gemini, and Mock providers with unified SSE normalization and bounded exponential backoff.
- **Single-Node SQLite to Multi-Node BEAM Cluster**: Zero-config SQLite WAL mode by default; flip `SUPER_PI_STORAGE_BACKEND=postgres` with `libcluster` + `Horde` for multi-node failover, OpenTelemetry traces, and Prometheus metrics.

---

## Documentation

Full guides are available in `guides/` and published on [HexDocs](https://hexdocs.pm/super_pi/):

- [**Interfaces & Protocols**](guides/interfaces.md) — OpenCode setup, OpenAI HTTP Gateway, AG-UI, ACP (Zed/JetBrains), MCP (client & server), JSON-RPC 2.0, and Event Stream.
- [**Harnesses, Plugins & Capability Blocks**](guides/harnesses-and-plugins.md) — Built-in harnesses, writing & testing custom harnesses, 12-hook plugins, web access, durable memory, scheduler, and subagent delegation.
- [**Configuration, Providers & Security**](guides/configuration-and-security.md) — Model providers & retries, permissions & remote modes, workspaces & artifacts, authentication & ownership, and config matrix.
- [**Deployment, Clustering & Operations**](guides/deployment-and-operations.md) — PostgreSQL, multi-node BEAM clusters, observability (OTel/Prometheus), and property-based test tiers.

---

## License

MIT — see [LICENSE](LICENSE).
