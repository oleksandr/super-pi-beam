# Configuration, Providers & Security

### Model Providers (`SuperPi.AI.Provider`)

A provider owns one model API. `SuperPi.AI.Providers` picks the provider for a model:

1. In mock mode (`config :super_pi, mock_llm: true`) only the echo provider is active. Mock mode never turns on by itself.
2. Otherwise the first provider in `config :super_pi, :providers` whose `handles?/1` returns true serves the model. The default list is Gemini, Anthropic and OpenAI.
3. A model with no provider, or a provider without credentials, is an error. There is no silent fallback.

| Provider | Models | Key | Notes |
|---|---|---|---|
| Gemini | `gemini-*`, `google/*`, harness aliases | `GEMINI_API_KEY` | Live-tested. |
| Anthropic | `claude-*`, `anthropic/*` | `ANTHROPIC_API_KEY` | Messages API. Extended thinking is **off**; thinking blocks in the history are dropped. `--json-schema` is ignored. Not tested against the live API. |
| OpenAI | `gpt-*`, `o1*`, `o3*`, `o4*`, `openai/*` | `OPENAI_API_KEY` | Chat Completions, except GPT-6 Astra uses Responses for tool calls. `openai_base_url` points it at a compatible server (Azure OpenAI, vLLM, Ollama, a proxy). |

Anthropic and OpenAI settings are `anthropic_base_url`, `anthropic_models`, `anthropic_max_tokens` (default 8192), `anthropic_version`, `openai_base_url`, `openai_models` and `openai_max_tokens`. `gemini_base_url` replaces the Gemini endpoint (default `https://generativelanguage.googleapis.com/v1beta/models`). A model is listed in `/v1/models` and the CLI only when its provider has a key.

For an OpenAI-compatible gateway with short-lived bearer tokens, set `SUPER_PI_OPENAI_MODEL`, `SUPER_PI_OPENAI_BASE_URL` (including `/v1`), and `SUPER_PI_OPENAI_AUTH_COMMAND` (the path to an executable that prints the token to stdout). These shell settings apply outside the test environment. `OPENAI_API_KEY` takes precedence when set.

The auth command has a 10-second timeout and reports failures with the exit status and diagnostic output. Successful tokens are cached for at most 60 seconds, shortened to 30 seconds before a JWT's `exp` timestamp. Opaque tokens use the configured TTL because they contain no expiry information. Set `openai_auth_timeout_ms` and `openai_auth_cache_ttl_ms` in application config to adjust these values; a cache TTL of `0` disables caching. Diagnostic text on stderr is kept separate from the token on stdout.

By default, `gpt-6-sol` uses Chat Completions with `reasoning_effort: none`, and `gpt-6-astra` uses `/responses`. Configure model aliases, API selection, and reasoning effort without changing provider code:

```elixir
config :super_pi,
  openai_models: ["astra-latest", "gpt-6-sol"],
  openai_responses_models: ["gpt-6-astra", "astra-latest"],
  openai_reasoning_effort: %{"gpt-6-sol" => "none", "astra-latest" => "high"}
```

The lists and effort map replace their defaults. Model names use the spelling sent to the gateway, without the optional `openai/` prefix. Responses tools explicitly use `strict: false` to retain optional fields in the existing tool schemas.

All three providers read the stream with `SuperPi.AI.StreamNormalizer`, map text, tool calls and token usage, retry the failures listed below, and report the provider's own error message for other failures. The Anthropic and OpenAI providers are tested against a local server that replays the documented stream formats (`test/super_pi/ai/anthropic_openai_test.exs`, `provider_turn_test.exs`). The opt-in live tests (`--include live`) require credentials.

#### Retries and the call deadline

`SuperPi.AI.Retry` sets one policy for every provider. These failures retry: HTTP 408, 409, 429, 500, 502, 503, 504 and 529, a refused, reset or closed connection, a timeout, a stream that ends without its terminal event, and a retryable error event inside the stream. Other 4xx statuses fail the turn at once.

- **Backoff.** Retry `n` (from 0) waits a random time from 0 to `min(cap, base * 2^n)` (full jitter). A `Retry-After` header is a minimum. A turn retries 3 times, then fails with `:llm_retries_exhausted`.
- **The count survives a restart.** The machine stores `llm_retries` in the task state. A machine that stops during a model call counts that call as one more attempt.
- **Deadline.** `config :super_pi, :llm_call_deadline_ms` (default `600_000`) bounds one model call. `receive_timeout` only bounds the idle time of one read, so a slow stream could run without limit. When the deadline passes, the machine stops the call and ends the turn with an error. The next call gets a new deadline.
- **Tuning.** `:llm_retry_base_ms` (default `2_000`) and `:llm_retry_cap_ms` (default `60_000`) set the backoff ceiling and its highest value. The cap also limits `Retry-After`.

Jitter comes from `SuperPi.Id.random/0`. A test installs a seed with `SuperPi.Testing.Id.install/2` (use `global: true` when the model call runs outside the test process). A test with no seed gets no jitter: the delay equals its ceiling.

To serve an unsupported or exotic model, implement the `SuperPi.AI.Provider` behaviour and register it first in the list:

```elixir
config :super_pi, :providers, [MyApp.MyProvider, SuperPi.AI.Providers.Gemini]
```

### Permissions and Remote Modes

The `Permissions` plugin enforces three execution modes: `plan` (read-only), `accept-edits` (file edits, shell commands only from the allow list) and `auto`. Workspace confinement is on by default (`allowNonWorkspaceAccess: false`). Policy is data: `config :super_pi, :permissions`, `<app data dir>/settings.json`, and the session's `settingsOverride`. `permissions.deny` blocks matching shell commands in every mode. A harness can set a ceiling (`maxExecutionMode`). A mode above the ceiling is lowered to it, so no flag or request lifts `super-pi-planner` out of `plan`.

**Tool effects.** A tool states what a call does in an `"effects"` list on its spec: `read`, `fs_write`, `exec`, `net_read`, `net_write`, `state_write`. The decision depends only on the effects, the mode and the policy, and it never loosens as the mode rises.

| Effects of the tool | `plan` | `accept-edits` | `auto` |
|---|---|---|---|
| only `read` | allow | allow | allow |
| `net_read` (with `read`) | allow (unless `network_in_plan_mode: false`) | allow | allow |
| `state_write` (with `read`, `net_read`) | block | allow | allow |
| `fs_write`, `exec`, `net_write`, or no effects stated | block | block, except `write`, `edit` and allowed commands | allow |

So the artifact tools, `todo`, `delegate_subagent`, `ask_question` and the memory, web and schedule tools work in the default `accept-edits` mode that every Gateway, RPC and MCP caller gets. A tool that states no effects gets the old behaviour.

**Network policy.** Network egress is a second axis, separate from the mode: `network: "allow" | "allowlist" | "deny"` (default `"allow"`). `deny` refuses every tool with a network effect. `allowlist` allows a call whose `url` argument has a host in `networkAllowHosts` (an entry matches the host and its subdomains) and refuses a call without a URL. A workspace can also remove the capability: see *Workspaces and Artifacts*.

**Asking a person.** Two blocks can be lifted by a person: a shell command that is not in `permissions.allow`, and a tool that `accept-edits` does not allow by default (every MCP tool that its server does not mark read-only). When a client can answer, the call goes ahead to the tool task and the task asks. The client sees `tool_started`, then a `permission_request` event with four options (`allow_once`, `allow_always`, `reject_once`, `reject_always`, the ACP option kinds). The machine keeps answering `cancel`, `steer`, `get_state` and `compact` while the question is open. `allow_always` and `reject_always` change the session's `settingsOverride` (`permissions.allow`, `allowTools`, `deny`, `denyTools`). They never write `settings.json`, and a remote caller cannot send `settingsOverride`.

These blocks are never askable: a `permissions.deny` match, a mode block (Plan blocks edits and general shell execution), a workspace boundary, and the network policy.

**It fails closed.** With no client that can answer (the HTTP Gateway, headless `-p` runs, MCP tool calls, an RPC conversation nobody watches), a timeout, a cancel, or an answer that is not one of the four options, the call is blocked with the same message as before. `config :super_pi, :permissions, interactive_prompts: false` turns prompting off. `config :super_pi, permission_prompt_timeout_ms: 120_000` sets the wait. A `hooks.json` `PreToolUse` hook that answers `"decision": "ask"` uses the same path.

Gateway, RPC and MCP callers get a limited mode:

```elixir
config :super_pi, :permissions,
  remote_default_mode: "accept-edits",
  remote_max_mode: "accept-edits"
```

A caller may request any mode up to `remote_max_mode`. Gateway callers send the `x-super-pi-mode` header or an `execution_mode` body field. RPC callers set `agent.executionMode`. RPC callers cannot set `dangerouslySkipPermissions`, `settingsOverride` or workspace paths. Without config, a request can only tighten the mode. An unknown harness name is an error. Set `config :super_pi, fallback_harness: "<id>"` for a fallback, and `default_harness` to change the default.


### Workspaces and Artifacts

File and command tools act on a **workspace**. The workspace is configuration, set per conversation in `pi.agent["workspace"]` (for example through RPC `session.open` `agent`, or a harness default). Nothing assumes the local disk of the node.

| Kind | Where tools act | Survives node loss | Offered tools |
|---|---|---|---|
| `local` (default) | The node's disk, as before. The permission policy confines paths. | No | file, command |
| `shared` | A directory on storage that every node mounts (NFS, CephFS, a read-write-many volume). `{"kind": "shared", "root": "/mnt/shared/ws"}`. Paths are confined to `root`; writes take a PostgreSQL advisory lock, so two nodes cannot change one file at once. | Yes | file, command, artifacts |
| `scratch` | A temporary directory on the node that runs the task, removed when the task ends (`"lifetime": "conversation"` keeps it until the sweep, `scratch_ttl_hours`, default 24). `"base"` or `config :super_pi, scratch_dir` sets the parent. Paths are confined. | No | file, command, artifacts |
| `none` | No filesystem and no commands (API-style agents). | n/a | artifacts, MCP and web tools |

A tool that the workspace cannot serve is not offered to the model, and is refused if called. Each kind has the capabilities `fs`, `exec` and `net`, and `none` has only `net`. A tool states effects (see *Permissions and Remote Modes*) and the effects decide which capability it needs: `fs_write` needs `fs`, `exec` needs `exec`, `net_read` and `net_write` need `net`. The file and shell tools are matched by name. A tool that states no effects needs all three capabilities, so an unknown tool is not offered in a workspace that lacks one. Add `"network": false` to the workspace map (for example `{"kind": "local", "network": false}`) to remove `net`. The agent can then read a repository and cannot make outgoing calls. `Permissions` `network: deny` is a different control: the workspace decides whether the model sees a network tool, and the policy decides whether one call is allowed. A `shared` workspace without a `root` is an error, not a fall back to the local disk. A task that restarted (a crash or a failover) gets a new, empty scratch directory, and its first tool result says so.

**Artifacts** are the explicit storage API. A scratch directory disappears with its task or node. An artifact does not: it is stored by name, per conversation, in the database (PostgreSQL, or SQLite on a single node).

| Tool | Purpose |
|---|---|
| `artifact_put` | Save text (`content`) or a workspace file (`path`) under `name`. A second put replaces it. |
| `artifact_get` | Return an artifact, or write it into the workspace (`to_path`). |
| `artifact_list` | List the artifacts of the conversation. |

Limits: `artifact_max_bytes` (10 MiB) per artifact and `artifact_max_count` (200) per conversation. The backend is `SuperPi.Artifacts.Store`; set `config :super_pi, artifact_store: MyStore` to use another one, for example an S3-compatible bucket.

**Limits of confinement.** Confinement covers file tools and follows symlinks. A shell command runs with the workspace root as its working directory, but it is not sandboxed: a command can still reach other paths. Use an OS-level sandbox (container, VM) for untrusted commands. Placing a conversation on one node, so that a `scratch` or `local` workspace is where the turn runs, is part of the cluster work (Task 36).


### Authentication and Ownership

The Gateway and the RPC server are open on loopback by default. To require a key, set tokens in config or the environment:

```elixir
config :super_pi, gateway_tokens: [alice: "key-for-alice", bob: "key-for-bob"]   # or plain strings
```

```bash
export SUPER_PI_GATEWAY_TOKEN="key-one,key-two"
```

- **Gateway.** Send `Authorization: Bearer <key>`. A missing or wrong key gets `401` with the OpenAI error code `invalid_api_key`. `/` and `/health` stay open. The gateway refuses to bind a non-loopback address unless a token is configured.
- **RPC.** With tokens configured, call `auth.login` with `{"token": "..."}` before any other method. Without a valid login the server answers `-32001`.
- **Ownership.** The principal that creates a conversation owns it. Another principal asking for it gets the same answer as for a conversation that does not exist (`-32004` over RPC; a new conversation over the Gateway). Gateway session ids are per principal. A conversation without an owner (created by the CLI) belongs to `anonymous`, so it is reachable only when authentication is off.
- **MCP.** The MCP server runs over stdio for the process that started it. Its `tools/call` goes through the default harness's `before_tool` pipeline (permissions, protected paths), in the remote mode (`accept-edits` unless configured).


### Paths

No path is hardcoded. Global config, app data and extra discovery roots resolve from app config, then the environment (`SUPER_PI_CONFIG_DIR`, `SUPER_PI_DATA_DIR`, `SUPER_PI_DISCOVERY_ROOTS`), then the operating system default (`:filename.basedir/2`). See `SuperPi.Discovery`.

### First-Class Plugin Configuration Architecture

Plugins accept declarative configuration via `{PluginModule, opts}` or `{:alias, opts}` tuples. The `SuperPi.Extension` pipeline runner automatically unpacks these tuples and injects the options into `ctx[:config]` for all 12 extension lifecycle hooks (`run_on_input`, `run_before_agent_start`, `run_before_tool`, `run_after_run`, etc.).

The extension contracts also include `configure_agent/2` for durable defaults, `prepare_request/2` for request-only changes, `tools/1`, `tool_policy/3` and `execute_tool/3` for plugin-owned tools, `commands/0` for slash-command ownership, and `session_modes/2`, `select_mode/3` and `mode_state/2` for client-independent modes. Declare `lifecycle_effects/0` explicitly: the default `[:unknown]` disables lifecycle hooks in Plan. Use `[]` for passive hooks, read effects for inspection, and `[:audit]` only for internal transcript logging. Tool effects are checked separately by Permissions. See `SuperPi.Extension` for declaration schemas and migration from request results to `prepare_request/2`.

```elixir
defmodule MyCompanyHarness do
  alias SuperPi.Plugins

  use SuperPi.Harness,
    id: "my-company",
    name: "My Company Harness",
    description: "Coding agent with the company safety rules",
    plugins: [
      Plugins.Permissions,
      # Guard against accidental secret leaks and credential reads
      {Plugins.ProtectedPaths, [tools: ["write", "edit", "read"]]},
      # Intercept destructive terminal operations
      {Plugins.ConfirmDestructive, [tools: ["bash"]]},
      # Dynamic model cascading: Pro reasoning for planning -> Flash for coding
      {Plugins.JevRouter, [planning_model: "gemini-3.1-pro-preview", implementation_model: "gemini-3-flash-preview"]},
      # Fast inline bash evaluations bounded by a 10s timeout
      {Plugins.InlineBash, [timeout_ms: 10_000, max_output_bytes: 8_192]},
      # Automatic turn finalization commit
      {Plugins.AutoCommit, [commit_prefix: "[my-agent]", enabled: true]}
    ]
end
```

### Configuration Matrix: Files vs Environment Variables vs Session State

To maintain clean separation of concerns, Super-Pi-BEAM enforces a 3-tier configuration hierarchy:

| Configuration Scope | Target Storage / Location | What Belongs Here |
| :--- | :--- | :--- |
| **Tier 1: Declarative Files** | `lib/super_pi/harness/*.ex` (or application codebase) | **Architectural Structure & Constraints**: Plugin pipeline assembly, tool definitions, static execution boundaries (`timeout_ms`, `max_output_bytes`), auto-commit prefixes, and default cascade models. Kept in version control. |
| **Tier 2: Environment Variables** | `.env` / Shell Environment | **Secrets & Infrastructure Adapters**: API tokens (`GEMINI_API_KEY`, `SUPER_PI_GATEWAY_TOKEN`), database engine selection (`SUPER_PI_STORAGE_BACKEND=postgres`, `DATABASE_URL`), tracing (`OTEL_EXPORTER_OTLP_ENDPOINT`), fast operational overrides (`JEV_PLANNING_MODEL`, `JEV_IMPLEMENTATION_MODEL`), and host-specific path rules (`PROTECTED_PATHS`). Never committed. |
| **Tier 3: Durable Session State** | `pi.agent` document in SQLite / Postgres | **Dynamic Runtime Overrides**: Per-turn parameters passed by OpenCode, Gateway requests, or MCP callers (`model`, `temperature`, `thinking`, `effort`). Persisted durably across process crashes and branch forks. |

