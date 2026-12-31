# Interfaces & Protocols

Every Super-Pi interface renders the same typed `SuperPi.Event` stream, so a harness behaves identically across HTTP, editors, web front ends, MCP hosts, JSON-RPC clients, and the terminal.

## Recommended Harness Evaluation: OpenCode

**OpenCode** is the recommended interface for evaluating and testing the Super-Pi-BEAM harness. Super-Pi-BEAM natively integrates with OpenCode in two complementary modes:

### Mode 1: Upstream Model Provider (OpenAI-Compatible HTTP Gateway)
In this mode, OpenCode treats Super-Pi-BEAM as an upstream AI provider. When OpenCode submits a prompt, Super-Pi-BEAM runs its BEAM agent loop, executes workspace tools under OTP supervision, and streams back responses via Server-Sent Events (SSE):

1. **Start the Super-Pi Gateway**:
   ```bash
   # Standard logging (requests, session mapping, tool executions, completions):
   bin/super-pi gateway 4000

   # Verbose logging (streams live token deltas and thinking blocks to terminal):
   bin/super-pi gateway 4000 --verbose
   ```
2. **Configure OpenCode** (`~/.config/opencode/opencode.json`):
   ```json
   {
     "provider": {
       "super-pi": {
         "npm": "@ai-sdk/openai-compatible",
         "name": "Super-Pi BEAM",
         "options": {
           "baseURL": "http://127.0.0.1:4000/v1",
           "apiKey": "local-key"
         },
         "models": {
           "super-pi-code": {
             "name": "Super-Pi Code",
             "limit": { "context": 128000, "output": 8192 }
           },
           "super-pi-assistant": {
             "name": "Super-Pi Assistant",
             "limit": { "context": 128000, "output": 8192 }
           },
           "super-pi-librarian": {
             "name": "Super-Pi Librarian",
             "limit": { "context": 128000, "output": 8192 }
           },
           "super-pi-planner": {
             "name": "Super-Pi Planner",
             "limit": { "context": 128000, "output": 8192 }
           }
         }
       }
     }
   }
   ```
3. **Verify Models & Run Queries**:
   ```bash
   # List available models
   opencode models super-pi

   # Run a prompt through the assistant (no filesystem)
   opencode run "What is 15 plus 27?" --model super-pi/super-pi-assistant

   # Run a prompt through the coding harness (rules, skills, hooks, permissions)
   opencode run "Audit the codebase rules" --model super-pi/super-pi-code
   ```
4. **Inspect Durable Sessions**:
   ```bash
   bin/super-pi session list
   bin/super-pi session show <ID>
   ```

### Mode 2: Native Model Context Protocol (MCP) Server
In this mode, OpenCode acts as the client and invokes Super-Pi-BEAM's 4-layer safe sandbox tools (`read`, `write`, `edit`, `bash`, `grep`, `find`, `ls`, `harness_task`) over standard I/O:

```json
{
  "mcp": {
    "super-pi": {
      "type": "local",
      "command": ["/path/to/super-pi-beam/bin/super-pi", "mcp"],
      "enabled": true
    }
  }
}
```

Verify connection:
```bash
opencode mcp list
# ✓ super-pi connected (/path/to/super-pi-beam/bin/super-pi mcp)
```

---

### JSON-RPC Server

A JSON-RPC 2.0 server exposes sessions to editors and other programs (`session.open`, `session.submit`, `session.watch`, `session.fork`, and more; see `SuperPi.RPC.Server`). One JSON object per line, in both directions.

```bash
bin/super-pi rpc 4001            # TCP on 127.0.0.1 (loopback only)
bin/super-pi rpc --unix /run/user/1000/super-pi.sock   # Unix socket, file mode 0600
bin/super-pi rpc --stdio         # stdin/stdout, for an IDE that starts it as a subprocess
```

**Retrying `session.submit`.** `session.submit` waits for the end of the turn. It has a call timeout of 120 s (`config :super_pi, :rpc_submit_timeout_ms`). The server drops a submit that waited behind a running turn past that time and answers `expired`, so a client that gave up never starts a turn later. A call timeout is not a machine death: the server publishes no `turn_error` for it. To retry safely, send the optional `requestId` string in `params`. A second submit with the same `requestId` in the same conversation starts no turn and returns the result of the first turn. If the first turn did not complete, it returns an error that names its status. Without `requestId`, every submit starts a turn. The same key is the optional `requestId` of ACP `session/prompt` and the `Idempotency-Key` header of the gateway.

**Resuming `session.watch`.** Each `session.event` notification has the extra field `params.stream_seq`: the replay position of its newest event. The `session.watch` result has `stream_seq` too, the position of the newest event at that moment. After a reconnect, call `session.watch` again with the optional `after_seq` set to the last `stream_seq` the client processed. The server sends the events after that position that it still holds, through the same `K = 2` window. The position is a counter per conversation on the node of the machine. It is not the durable `seq`. The server keeps `:event_replay_size` events per conversation (default 256). If events are lost (the ring starts later, or the counter restarted because the machine moved to another node), the result has `"replay_gap": true`. The client then reads the stored history (`session.context`). Event payloads are unchanged. A client that ignores `stream_seq` and `after_seq` works as before. The SSE streams (the OpenAI-compatible chunks and AG-UI) have no event ids, so they have no resume parameter. An AG-UI client that reconnects to `GET /agui/v1/sessions/:id/events` gets a state snapshot and a messages snapshot.

In `--stdio` and `mcp` modes stdout carries protocol lines only; logs go to stderr (`SUPER_PI_LOG_STDERR=1`, set by the launcher). With tokens configured, a client must call `auth.login` first (see *Authentication and Ownership*).

### MCP: Client and Server

Super-Pi-BEAM is an MCP client and an MCP server. Both sides speak the protocol versions `2025-06-18`, `2025-03-26` and `2024-11-05`. The server does not support `2026-07-28`.

#### Use MCP servers (client)

`super-pi mcp add|remove|enable|disable|list` edits `<global config dir>/mcp_config.json`. Each entry under `"mcpServers"` has one of two shapes.

A local process over stdio:

```json
{
  "mcpServers": {
    "files": { "command": "npx", "args": ["-y", "some-server"], "env": { "TOKEN": "..." } }
  }
}
```

A hosted server over Streamable HTTP:

```json
{
  "mcpServers": {
    "docs": {
      "url": "https://mcp.example.com/mcp",
      "headers": { "Authorization": "Bearer ${DOCS_TOKEN}" }
    }
  }
}
```

| Command | Entry written |
|---|---|
| `super-pi mcp add files my-mcp-server` | `command` (and `args` for the words after it) |
| `super-pi mcp add docs https://mcp.example.com/mcp` | `url` |

Rules for `url` entries:

- `serverUrl` is accepted as an alias of `url`.
- `headers` is a map. `${ENV_VAR}` in a value is replaced from the environment when the server starts. A variable that is not set fails that server with `{:missing_env, [...]}`, and the other servers still start.
- OAuth is not supported. Put a bearer token in `Authorization`.
- An entry with both `command` and `url` runs the command.
- `"disabled": true` skips an entry.

Transport behavior (`SuperPi.MCP.Transport.StreamableHTTP`):

- The server may answer a `POST` with `202`, with JSON, or with `text/event-stream`. All three work.
- The client sends `Mcp-Session-Id` and `MCP-Protocol-Version` on every request after `initialize`.
- When the server answers `404` for a session, the client runs the handshake again once and repeats the request.
- When the first `POST` gets `405` (or `404`), the client falls back to the deprecated HTTP+SSE transport. It refuses an `endpoint` on another origin.
- When the client stops, it sends `DELETE` to end the session.

Tools join the catalog as `mcp__<server>__<tool>`. Each tool carries an `effects` list, which the permission policy uses:

| Server annotation | Effects | `plan` | `accept-edits` | `auto` |
|---|---|---|---|---|
| `readOnlyHint: true` | `net_read` | allowed | allowed | allowed |
| anything else | `net_write` | blocked | prompt | allowed |

The `network` setting (`deny`, `allowlist`) applies to every MCP tool, stdio tools included.

#### Use Super-Pi as an MCP server

Over stdio, set the host's command to `super-pi mcp` (with no arguments). Over HTTP, the gateway serves the endpoint `POST /mcp`. Gateway authentication, drain and TLS apply to it.

```json
{
  "mcpServers": {
    "super-pi": {
      "url": "http://127.0.0.1:4000/mcp?harness=super-pi-code",
      "headers": { "Authorization": "Bearer ${SUPER_PI_GATEWAY_TOKEN}" }
    }
  }
}
```

| Request | Answer |
|---|---|
| `POST` with a request | `200`, JSON (or one SSE event when the client accepts only `text/event-stream`) |
| `POST` with notifications only | `202` |
| `initialize` | also returns `Mcp-Session-Id` |
| `GET` | `405` (the server pushes no messages) |
| `DELETE` | `200`, ends the session |

- A request without a session id gets `400`. An unknown or expired session gets `404`, and the client starts a new one.
- A session belongs to the principal that opened it. Sessions live on one node. Limits: `mcp_session_ttl_ms` (1 hour), `mcp_max_sessions` (1000).
- With no gateway token configured, a request with a foreign `Origin` header gets `403`. Loopback origins pass. Add others with `config :super_pi, :mcp_allowed_origins, [...]`.
- `?harness=<id>` on the `initialize` request selects the harness of direct tool calls. Without it, the server uses `config :super_pi, :mcp_harness`, then the default harness.

What the server offers:

- **Tools.** `read`, `write`, `edit`, `bash`, `grep`, `find`, `ls` and `harness_task`. Each has the annotations `readOnlyHint`, `destructiveHint`, `idempotentHint` and `openWorldHint`. Results carry `structuredContent` when the tool returns structured data.
- **Harness selection.** `harness_task` takes `prompt` and an optional `harness` (an id from `prompts/list`). It returns `structuredContent` with `harness` and `conversation_id`.
- **Prompts.** One prompt per harness, plus the alias `plan_architecture`. Each takes a `goal`.
- **Resources.** `superpi://workspace/context`, `superpi://workspace/tools`, and the conversations that this connection started.
- **Resource template.** `superpi://conversation/{id}/transcript` returns the transcript as JSON lines. Another principal does not find the conversation.

The server logs the `protocolVersion` that each host requests at debug level. Set the log level to `debug` and connect a host to see which version the host asks for.

```elixir
config :super_pi,
  mcp_clients: true,             # set false to never start servers
  mcp_tool_exposure: :direct,    # :deferred lists them only through `tool_search`
  mcp_startup_timeout_ms: 10_000,
  mcp_call_timeout_ms: 60_000
```

A client that starts an ACP session can hand over `mcpServers` (stdio and HTTP). `SuperPi.MCP.Manager.add_servers/2` starts them and adds their tools to the catalog.

### The Event Stream (`SuperPi.Event`)

A conversation publishes typed events on the PubSub topic `conversation:<id>` as `{:conversation_event, id, wire_map}`. One struct, with one builder function per type, defines them. Each event has `type`, `conversation_id`, `turn_id` (the id of the turn task), `timestamp_ms` and `v` (schema version, `1`). The payload keys stay at the top level of the wire map, so a consumer that read the earlier untyped maps keeps working.

| Group | Types |
|---|---|
| Turn | `turn_started`, `turn_completed` (with `stop_reason`), `turn_error`, `turn_cancelled` |
| Streaming | `text_delta`, `thinking_delta`, `toolcall_delta`, `message_completed`, `stream_reset` |
| Tools | `tool_started`, `tool_blocked`, `tool_completed` |
| Questions | `permission_request`, `ui_request`, `ui_resolved` |
| State | `state_changed`, `mode_changed`, `usage_updated`, `plan_updated`, `compaction_completed`, `notice` |

**Delivery and memory.** A consumer subscribes with `SuperPi.Event.subscribe/2`. A node publishes an event to its own subscribers, and relays it only to the nodes that have a subscriber (a process group per conversation). Each subscriber has a bounded buffer between the publisher and its mailbox. The mailbox holds at most `:event_consumer_window` events (default 100). The buffer holds at most `:event_buffer_max` events (default 1000). When the buffer is full, consecutive `text_delta` or `thinking_delta` events of one message merge into one (up to 64 KiB), so the text stays whole. If an event cannot merge, the buffer drops its oldest delta, then its oldest event. Delivery is at most once. A slow client does not make the server use more memory. The RPC watch queue (`K = 2` window) merges text deltas in the same way when it is full.

The machine publishes the turn events itself, so every consumer sees them, whoever submitted the turn. A *renderer* turns events into the output of one protocol. A renderer is a pure state machine (`init/1`, `render/2`, `flush/1`), not a process. The transport owns the socket and the renderer owns only its projection state, so a renderer needs no socket in a test.

| Renderer | Output |
|---|---|
| `SuperPi.Event.Renderer.OpenAI` | `chat.completion.chunk` maps for the Gateway SSE stream |
| `SuperPi.Event.Renderer.RPC` | the wire map (identity) |
| `SuperPi.Event.Renderer.TUI` | tagged terminal items (`{:text, ...}`, `{:permission, ...}`) |
| `SuperPi.Event.Renderer.ACP` | `session/update` payloads and `session/request_permission` params |
| `SuperPi.Event.Renderer.AGUI` | AG-UI event maps |

### ACP: Use Super-Pi in Zed, JetBrains and Other Editors

`bin/super-pi acp` runs an [Agent Client Protocol](https://agentclientprotocol.com) agent over stdio. The editor starts it as a subprocess. For Zed (`settings.json`):

```json
{
  "agent_servers": {
    "Super-Pi": { "command": "/path/to/super-pi-beam/bin/super-pi", "args": ["acp"], "type": "custom" }
  }
}
```

For a Zed GUI launch, use a small wrapper script that exports `SUPER_PI_OPENAI_MODEL`, `SUPER_PI_OPENAI_BASE_URL`, and `SUPER_PI_OPENAI_AUTH_COMMAND`, then executes `bin/super-pi acp`. Point the agent entry's `command` at that script. Keep the script's stdout free of shell startup messages; ACP uses stdout for JSON-RPC only.

```sh
#!/bin/sh
export SUPER_PI_OPENAI_MODEL=gpt-6-astra
export SUPER_PI_OPENAI_BASE_URL=https://gateway.example/v1
export SUPER_PI_OPENAI_AUTH_COMMAND=/absolute/path/to/token-command
exec /absolute/path/to/super-pi-beam/bin/super-pi acp
```

Make the wrapper executable with `chmod +x /path/to/wrapper` and use `"args": []` for that agent entry. Set any PATH entries needed by the token command in the wrapper itself.

ACP is bidirectional: the agent also sends requests to the editor and waits. `SuperPi.ACP.Server` keeps a table of outstanding requests for that. It does not reuse the JSON-RPC server, which only answers.

| ACP | Super-Pi |
|---|---|
| `initialize` | Agent capabilities, `authMethods` (a token when the gateway needs one), the harness capabilities in `_meta.superPi.harnesses` |
| `session/new` | A conversation with `workspacePaths` from `cwd` and `additionalDirectories`. `_meta.harness` selects the harness (default: `super-pi-code`). The `sessionId` is an opaque string (`acp_...`), stored in the session table, so an editor can resume it after a restart |
| `session/load` | Resumes the conversation and replays its history as `session/update` notifications |
| `_superpi/session/fork` | Forks the conversation at its latest entry into a new session |
| `session/prompt` | Runs in a supervised task, so `session/cancel` can arrive during the prompt. `stopReason`: `end_turn`, `cancelled`, or `refusal` for an error. An optional `requestId` string makes a retry start no second turn (see *JSON-RPC Server*) |
| `session/cancel` | Cancels pending questions first, then the turn |
| `session/set_mode`, `session/set_config_option` | Select a configured profile, or a permission mode for harnesses without Profiles; both respect remote and harness ceilings |
| `session/request_permission` | The `permission_request` event, with the four ACP option kinds |

Super-Pi does not delegate `terminal/*` to the editor. `SandboxRunner` gives process-group kill, output spill and the sandbox, and an editor terminal gives none of that and bypasses `permissions.deny`. A running command shows as a tool call of kind `execute`. File reads use the editor only for the unsaved buffer: `config :super_pi, :acp, fs_delegation: :unsaved_only | :never | :always` (default `:unsaved_only`). `SuperPi.Env.ClientFS` asks the editor only when the editor advertised `fs/read_text_file`, the machine runs on the same node, and the path is inside the workspace. Writes stay on the server. A minimal client is in `examples/acp_client.exs`.

#### Ask, Plan and Build

Select **Super-Pi** in Zed's agent panel, then use its mode picker. New local CLI and ACP Code sessions start in **Ask**. Set the external agent's `default_mode` to `"ask"` and use **⋯ → Reload Agent** after upgrading. Both ACP `modes` and `configOptions` (category `mode`) describe the same selection; `session/set_mode` and `session/set_config_option` share the selector and emit both update notifications.

| Profile | Use it for | Behavior |
| --- | --- | --- |
| **Ask** | Repository questions, architecture discussion, code review | Inspects files and read-only documentation, answers with file references. Does not force an implementation plan. |
| **Plan** | Designing a change before implementation | Inspects code, compares options, proposes an implementation and verification plan. Calls `switch_mode` with that plan to request Build. |
| **Build** | Implementation and verification | Offers the full harness tool set; edits are permitted, commands outside the allow list ask first. |

The model's `switch_mode` request requires human approval whenever the permission rank increases. The dialog includes the proposed plan. Rejection, cancellation, timeout, or no connected client leaves the mode unchanged. Lowering permissions needs no dialog. Explicit user selection through the picker or `/mode` switches directly. History, approved command prefixes, and trusted folders stay in the same conversation.

```sh
bin/super-pi --workflow ask -p "Review the authentication code for correctness"
bin/super-pi --workflow plan -p "Design cache invalidation for this service"
bin/super-pi chat --workflow build
```

In chat, use `/mode ask`, `/mode plan`, `/mode build`, or `/mode <custom-id>`. `/workflow` is a compatibility alias. `/plan <task>` selects Plan and submits the task. Legacy `/mode plan`, `/mode accept-edits`, and `/mode auto` still work within the harness ceiling. `--continue` and `--conversation` preserve the active profile, including its definition snapshot; explicit flags can select another. Existing `workflowMode` sessions migrate to `pi.agent.profile`.

`SuperPi.Plugins.Profiles` can be composed into any harness. `Harness.Code` is the coding example (Ask, Plan, Build). `Harness.Assistant` is the non-coding example:

```elixir
{Plugins.Profiles,
 profiles: [
   %{id: "assist", name: "Assist", execution_mode: "accept-edits", tools: :all},
   %{id: "quick", name: "Quick answer", execution_mode: "accept-edits", tools: :all,
     effort: "low", prompt: "Answer briefly. ..."},
   %{id: "research", name: "Research", execution_mode: "plan",
     tools: {:only, ["web_search", "web_fetch"]}, effort: "high",
     prompt: "Compare several sources and explain your findings. ..."}
 ],
 default: :assist,
 discover: false}
```

The default `assist` profile keeps the Assistant's previous behaviour. Switch with `/mode quick` or `/mode research`. Leaving `research` for `assist` raises permissions, so it asks the human. `Planner` stays one read-only boundary, so it does not compose Profiles. `Librarian` runs with no human present, so profiles add nothing there.

Profiles requires an explicit list of valid maps; it has no built-in persona defaults. Code supplies `SuperPi.Harness.CodeProfiles.all()`, and Assistant lists its three maps inline. Each profile has `id`, `name`, `description`, `execution_mode`, `tools` (`:all`, `{:only, names}`, or `{:except, names}`), and `prompt`. Omitted `execution_mode` defaults to read-only `plan`. Optional `model` and `effort` override a request without replacing the base settings. Explicit effort reaches the OpenAI Chat/Responses adapters; support in other providers depends on their adapter. Place Profiles before PromptCustomizer so its request hook filters tools before prompt assembly. Tool declarations and all durable hooks finish before any request hook runs, including providers added through `extra_plugins`.

Profiles only filter the composed harness loadout and cannot exceed `maxExecutionMode`. The plugin adds the administrative `switch_mode` tool and owns `/mode`, `/workflow` and `/plan` regardless of its order relative to SlashCommands. The separate Approvals plugin supplies command/folder approval requests and constrained Git inspection; administrative requests remain available across profiles and respect deny rules. Permissions is the single policy gate for both tool presentation and forced calls, including excluded tools in Build. Lifecycle plugins with undeclared or mutating effects are inactive in Plan. Passive safety hooks explicitly declare `[]`; internal transcript logging declares `[:audit]`. The built-in Planner harness does not compose Profiles and stays read-only (mode `plan`, ceiling `plan`). ACP and CLI use the generic `SuperPi.SessionModes` contract; harnesses without a mode provider keep the permission-mode picker. Gateway, RPC and MCP sessions are capped at `remote_max_mode`, including a `/mode` typed in chat. Markdown subagent roles are outside this phase. Agent files whose `model` is `inherit` or a family alias (`sonnet`, `opus`, `haiku`) use the harness model.

With discovery enabled, a Markdown file adds a mode without Elixir. Search order is nearest workspace ancestor first (up to the Git root), `.agents/agents`, `.opencode/agents`, then `.claude/agents`; configured profiles take precedence. Global `<config-dir>/agents` is also searched. For example, `.agents/agents/reviewer.md`:

```markdown
---
description: Review changes for correctness and maintainability
mode: primary
tools: [Read, Grep, Glob]
model: gpt-6-astra
---
Report prioritized actionable findings with file references and supporting evidence.
```

The supported common front matter is `description`, `mode` (`primary` or `all`; `subagent` is reserved for phase 2), `model`, and `tools` (comma-separated names, lists, or OpenCode boolean maps). The body is the prompt. Imported profiles default to read-only; native `execution_mode` and `effort` fields are supported too. Invalid files are ignored. A changed file updates the catalog on reload or selection but cannot silently raise an active profile's permissions; reselect it to apply the new definition.

#### Approve commands from chat

In **Ask, Plan or Build**, say, for example:

> Allow commands beginning with git log, git status and git diff for future sessions.

The agent calls `request_command_approval`, which shows the exact argument prefixes in Zed's permission dialog (or the CLI). Choose **Allow for this conversation**, **Save for future sessions**, or **Reject**. Chat text alone does not grant permission, and this request executes no commands. After upgrading, use the agent panel’s **⋯ → Reload Agent** in Zed to load the new tools; existing conversations get them on their next turn.

Conversation approvals live in `pi.agent.settingsOverride.permissions.commandPrefixes` and survive resume. **Save for future sessions** merges rules into `<app data dir>/command-rules.json`; on macOS the default is `~/Library/Application Support/super-pi/command-rules.json`, configurable with `SUPER_PI_DATA_DIR`. Rules apply across projects for the local CLI and Zed/ACP. New Gateway/RPC sessions cannot enable, save or inherit these user rules; their existing session approvals remain available. A saved file looks like:

```json
{
  "version": 1,
  "allow": [["git", "log"], ["git", "status"], ["git", "diff"]]
}
```

Approvals are namespaced by the tool they cover. `request_command_approval` takes `namespace`: `bash` (default) approves shell commands; `git_inspect` approves only the sandboxed `git_inspect` tool, so approving `git diff` there never lets bash run `git diff`. A `git_inspect` rule is stored as `{"namespace": "git_inspect", "prefix": ["git", "diff"]}`. A bare word list, as in the example above and in files written before namespaces existed, is a bash rule. A bash prefix does not cover a trailing `--output`, `--ext-diff`, `--exec` or `-c` option (or an abbreviation of a long one) unless the saved prefix itself contains that word; such a command prompts instead.

Remove a prefix from that file to revoke the persistent approval. Rules are reread for each tool call. Existing `settings.json` entries such as `permissions.allow: ["command(git diff)"]` still work; explicit deny rules take precedence. Prefix matching compares literal argument words. An `&&` chain is allowed in Build when **every command** matches an approved prefix or a `command(...)` rule; rules from both sources can be combined. For example, approving `git status`, `git fetch`, and `git log` covers `git status --short --branch && git fetch origin && git log --oneline --max-count=5 HEAD && git log --oneline HEAD..origin/main`. A missing approval prompts for the whole chain; a denied command blocks it. Quoted `&&` stays part of its argument. Other shell operators (`||`, `;`, pipes and backgrounding), redirects, escapes, and expansions still require approval of the exact whole command in Build. An exact approval of a script never approves a longer script with appended commands.

**Ask** and **Plan** can update approvals and use `git_inspect` for `git log`, `git status` and `git diff` with supported read-only flags; prefixes approved in the `git_inspect` namespace skip its prompt. Git inspection disables pagers, external diff/textconv helpers and optional Git locks, and refuses output-file options and `--no-index`. Other commands and edits still require Build. **Build** uses saved prefixes for shell commands. The ordinary execution prompt's **Always allow** continues to remember that command for the current conversation; use `request_command_approval` to propose a reusable prefix or save it across sessions.

### Multiple folders and workspace approval

Super-Pi advertises ACP `agentCapabilities.sessionCapabilities.additionalDirectories` and accepts the absolute paths Zed sends in `additionalDirectories` on session creation and load. All supplied folders become workspace roots. Relative file paths and commands use the primary `cwd`; use absolute paths or an explicit command `cd` to target another root. Editor buffer reads work in secondary roots too. Reloading refreshes the editor-supplied roots, and forks retain the current roots.

In **Ask**, **Plan**, or **Build**, you can also say:

> Trust /absolute/path/to/another-repository for this conversation.

The agent calls `request_workspace_access`, which shows the resolved directory and a **Trust folder for this conversation** / **Reject** dialog. Approval records that folder in `pi.agent.approvedWorkspacePaths`, so it survives reloads and forks. File tools may touch it, but hooks, rules, skills and profiles are discovered only from `workspacePaths`, so a trusted folder cannot run its own project code. It does not grant access to other conversations, change the primary working directory, or update Zed's own project-trust settings. New Gateway/RPC sessions and shared/scratch/none workspaces cannot use this approval flow. Policy can disable it with `permissions.denyTools: ["request_workspace_access"]`.

Command approval and folder access are separate. After trusting a folder, Ask and Plan can inspect it without editing, and Build can edit it subject to existing protected-path and command rules. General shell execution is not a filesystem sandbox; see *Limits of confinement*. After upgrading, use **⋯ → Reload Agent** in Zed so it receives the multi-root capability and the new tool. An existing thread can request folder access without moving to another project or starting over.

### AG-UI: Stream a Run to a Web Front End

The Gateway also serves [AG-UI](https://docs.ag-ui.com) over Server-Sent Events. It uses the same authentication, drain and trace plugs as the OpenAI routes.

| Route | Does |
|---|---|
| `POST /agui/v1/run` | Body: a `RunAgentInput` (`threadId`, `runId`, `messages`, optional `forwardedProps` with `harness` and `executionMode`). Streams the run. This is the shape that `@ag-ui/client`'s `HttpAgent` expects. |
| `GET /agui/v1/sessions/:id/events` | Attaches to a live conversation: `STATE_SNAPSHOT`, `MESSAGES_SNAPSHOT`, then live events. |
| `POST /agui/v1/sessions/:id/input` | `{"type": "prompt" \| "permission" \| "answer" \| "cancel", ...}`. |

Mapping: `text_delta` becomes `TEXT_MESSAGE_START` and `TEXT_MESSAGE_CONTENT`. `thinking_delta` becomes the `REASONING_*` events. `toolcall_delta` becomes `TOOL_CALL_START` and `TOOL_CALL_ARGS`. `tool_started` becomes `TOOL_CALL_END`, because in AG-UI that event means *arguments complete*. `tool_completed` becomes `TOOL_CALL_RESULT`. The turn events become `RUN_STARTED`, `RUN_FINISHED` and `RUN_ERROR`. `compaction_completed` becomes `MESSAGES_SNAPSHOT`. `permission_request` and `ui_request` become `CUSTOM` events.

State goes out as `STATE_SNAPSHOT` (status, mode, model, usage, plan, pending permission) and then `STATE_DELTA` events, JSON Patch computed in the renderer. The durable document layer does not give a patch stream: only `pi.agent` keeps ops, and `pi.live` and `pi.usage` do not. After a disconnect, `GET .../events` sends a fresh snapshot. The snapshot covers whatever the gap lost. There is no ack window as in the JSON-RPC server: SSE is one-way, and a failed write cancels the turn. Deltas within about 16 ms merge into one content event.

#### Try it: a live AG-UI terminal client

`examples/agui_client.exs` is a terminal front end for this stream. It shows what a web app gets from `/agui/v1`:

- streamed text and reasoning
- tool calls as cards (arguments, run time, result)
- a plan checklist, status and token usage, from a client-side state store (`STATE_SNAPSHOT` plus `STATE_DELTA` applied as JSON Patch)
- permission requests, `ask_question` prompts, notices and subagents (`CUSTOM` events), answered through `/input`
- a summary per run, with a tally of the AG-UI events received

Use two terminals in the repository root.

```bash
# Terminal 1: gateway. Needs a provider key (for example GEMINI_API_KEY) or SUPER_PI_OPENAI_*.
bin/super-pi gateway 4000

# Terminal 2: one run, or a REPL (no argument: every line is a run on one thread)
mise exec -- mix run examples/agui_client.exs "what is 15 plus 27?"
mise exec -- mix run examples/agui_client.exs
```

A prompt that shows most event types: `Plan three steps with the todo tool, list the files here, read mix.exs, then ask me with ask_question which dependency to explain.` Answer a permission or question box with its number.

**Without an API key**, start the gateway with the echo provider. It replies `Echo: <prompt>`, so you see the run, state and summary output but no tools:

```bash
SUPER_PI_SQLITE_PATH=/tmp/agui-mock.db mise exec -- mix run --no-halt -e '
Application.put_env(:super_pi, :mock_llm, true)
{:ok, _} = Supervisor.start_child(SuperPi.Supervisor, {SuperPi.Gateway.Server, port: 4000})
Process.sleep(:infinity)'
```

**See the raw protocol**: `SUPER_PI_RAW=1` prints each SSE frame before the line it produced. Or use curl:

```bash
curl -N -X POST http://127.0.0.1:4000/agui/v1/run -H 'content-type: application/json' \
  -d '{"threadId":"t1","runId":"r1","messages":[{"id":"m1","role":"user","content":"hi"}]}'
```

| Variable | Default | Effect |
|---|---|---|
| `SUPER_PI_URL` | `http://127.0.0.1:4000` | Gateway base URL |
| `SUPER_PI_GATEWAY_TOKEN` | none | Bearer token |
| `SUPER_PI_THREAD` | fresh id | Reuse to continue a conversation |
| `SUPER_PI_HARNESS`, `SUPER_PI_MODE` | server default | `forwardedProps.harness`, `forwardedProps.executionMode` |
| `SUPER_PI_RAW` | off | `1` prints raw frames |

If the client prints `connection refused`, the gateway is not up yet. Wait for its `Running SuperPi.Gateway.Router` log line.


---

### HTTP Gateway Reference (OpenAI-compatible inference endpoint)

**Contract.** The gateway implements the OpenAI **Chat Completions** API (`POST /v1/chat/completions`, `GET /v1/models`) as an *inference provider*. Any client that talks to an OpenAI-compatible provider (OpenCode, the AI SDK, LiteLLM, plain `curl`) can use it with `baseURL = http://127.0.0.1:4000/v1`.

**One difference matters.** The gateway is an agent behind a model-shaped door, not a model proxy. The server runs the agent loop: it calls the LLM, executes tools (`read`, `write`, `edit`, `bash`, ...) itself under the permission policy, and returns the final answer. The client sends a prompt and gets text back. The client does not execute tools.

```bash
bin/super-pi gateway 4000            # loopback only; add --verbose for token-level logs
```

**Endpoints**

| Endpoint | Behavior |
|---|---|
| `GET /` and `GET /health` | Status. Always open. |
| `GET /v1/models` | The four harness ids (virtual models, each with its `capabilities`) plus models of every configured provider. Older harness ids are accepted but not listed. |
| `POST /v1/chat/completions` | Chat completion, `stream: false` (JSON) or `stream: true` (SSE `chat.completion.chunk` events, ending with `data: [DONE]`). |
| `POST /agui/v1/run`, `GET /agui/v1/sessions/:id/events`, `POST /agui/v1/sessions/:id/input` | AG-UI over SSE. See *AG-UI*. |
| `POST /mcp` (and `DELETE`) | MCP over Streamable HTTP. See *MCP*. |
| `POST /v1/triggers/:token` | Webhook trigger of one schedule. The trigger token authenticates, not the gateway token. See *Scheduler*. |

**Request**

```bash
curl http://127.0.0.1:4000/v1/chat/completions \
  -H 'Authorization: Bearer <key>' \            # only when tokens are configured
  -H 'x-session-id: my-chat' \                  # keeps one conversation across requests
  -H 'x-super-pi-mode: plan' \                  # optional, can only tighten the permission mode
  -d '{"model": "super-pi-code", "stream": true,
       "messages": [{"role": "user", "content": "List the files in lib/"}]}'
```

- `model`: a harness id (a virtual model that picks an agent persona with its own plugins and tools) or a model that a registered provider serves, which is passed through to that provider. Anything else returns `404 model_not_found`. A model whose provider has no key returns `503 provider_not_configured`. `GET /v1/models` lists exactly the accepted values.
- **Sessions.** Conversations are durable and live on the server. Send `x-session-id` (or `session_id` in the body) to continue one, or `x-conversation-id` to attach by id. The session-id-to-conversation map is stored in the database, so it survives a restart. The first request of a session seeds the prior `messages`. Later requests use only the **last user message**, because the server already holds the history. Without a session id, every request starts a new conversation.
- **Retries.** The optional `Idempotency-Key` header (at most 255 characters) makes a retry safe within one conversation, so send it with `x-session-id` or `x-conversation-id`. A second request with the same key starts no turn and gets the reply of the first turn. Without a key, every request starts a turn. A request that waits behind a running turn is dropped after its timeout (120 s, 300 s when streaming), so a client that gave up never starts a turn later.
- **Streaming.** Answer text arrives as `delta.content`. Reasoning and tool progress arrive as `delta.reasoning_content`, so a client can show them without mixing them into the answer. `usage` is reported once. A failed turn ends with `finish_reason: "error"`.
- **Errors** use the OpenAI shape `{"error": {"message", "type", "code"}}`: `400 invalid_params`, `401 invalid_api_key`, `404 model_not_found`, `503 provider_not_configured`.
- **Authentication, ownership and modes**: see *Authentication and Ownership* and *Permissions and Remote Modes*.

**Limitations**

| Not supported | What happens |
|---|---|
| Client-defined `tools`, `tool_choice`, `functions` | Ignored. The agent uses its own server-side tools. The response never contains `tool_calls`. |
| `temperature`, `top_p`, `max_tokens`, `stop`, `seed`, `n`, `stream_options`, `response_format` | Ignored. One choice is returned. Use harness and agent configuration instead. |
| Images and other non-text content parts | Dropped. Only text is read. |
| `/v1/completions`, `/v1/embeddings`, `/v1/responses`, `/v1/audio/*`, `/v1/images/*` | `404`. |
| Replaying history from the client | Later requests in a session use only the last user message. Edited or regenerated earlier messages are not applied. |
| Concurrent requests on one session | Queued by the conversation, not run in parallel. |
| A model that is not a harness or provider model | `404 model_not_found`. There is no silent fallback. |
| Rate limits, quotas, per-key budgets | None. |
| TLS | None. Put a reverse proxy in front for a non-loopback bind. |
| Multi-node serving | Supported with PostgreSQL (see *Multi-Node Cluster*). A load balancer may send a request to any node. |
| Token counts for streamed turns | Reported from the provider when it gives them. Not estimated. |


---

## Alternative Demos & Interactive Modes

### 1. Live Google Gemini Agentic Demo
Ensure `GEMINI_API_KEY` is exported in your environment, then run:

```bash
mise exec -- mix run examples/gemini_live_demo.exs
```

### 2. Interactive `Owl` Terminal UI
```bash
mise exec -- mix run examples/interactive_tui.exs
```
Supported slash commands inside the TUI:
- `/status` — Render the live ANSI status bar (conversation ID, model, state, token usage).
- `/context` — Inspect derived message count and active tools.
- `/compact` — Trigger manual context compaction.
- `/quit` — Exit the session.

### 3. External JSON-RPC 2.0 Showcase Client
Starts `SuperPi.RPC.Server` on a local TCP port and drives a full session (`session.open`, `session.watch` with `K = 2` backpressure, `session.ack`, `session.submit`):

```bash
mise exec -- mix run examples/rpc_showcase_client.exs
```

### 4. ACP Client
Starts `bin/super-pi acp` as a subprocess, creates a session, sends one prompt, prints the streamed text and answers permission requests on the terminal. It does what an editor does:

```bash
mise exec -- mix run examples/acp_client.exs "list the files in this directory"
```

### 5. AG-UI Client
A terminal front end for the AG-UI stream: tool cards, plan checklist, live state, permission prompts. Needs a running gateway (`bin/super-pi gateway 4000`), or the echo-provider gateway for a run with no API key. Setup and options are in *AG-UI: Try it*.

```bash
mise exec -- mix run examples/agui_client.exs "what is 15 plus 27?"
```

---

