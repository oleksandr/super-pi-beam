# Harnesses, Plugins & Capability Blocks

## Pluggable Harness Architecture (`SuperPi.Harness`)

A harness is a named persona. It is a plugin set plus defaults for the conversation's `pi.agent` document (model, effort, mode, workspace, tools, system prompt). The core engine knows nothing about personas. Every persona implements the `SuperPi.Harness` behaviour:

```elixir
defmodule SuperPi.Harness do
  @callback id() :: String.t()
  @callback name() :: String.t()
  @callback description() :: String.t()
  @callback extensions(keyword()) :: list(module() | {module(), term()})
  @callback agent_defaults(keyword()) :: map()
  @callback capabilities() :: map()            # optional
end
```

`capabilities/0` is a machine-readable summary (id, plugins, tool loadout, workspace kind, modes). `GET /v1/models`, `bin/super-pi harnesses`, RPC `workspace.metadata` and ACP `initialize` use it. A harness without it still works: `SuperPi.Harness.capabilities/1` builds a summary from its metadata.

### Built-in Harnesses

| Harness | Id | The line that separates it |
|---|---|---|
| `SuperPi.Harness.Code` | `super-pi-code` | **Changes a repository, and can undo the change.** `GitCheckpoint` and `AutoCommit` (off by default), rules, skills, hooks, slash commands, model cascading (`JevRouter`). |
| `SuperPi.Harness.Assistant` | `super-pi-assistant` | **Works with a person and reaches the web.** `Questionnaire`, `StructuredOutput`, `Handoff`, `Subagent`, `Web`, `CustomCompaction`. `Profiles` (assist, quick, research). Workspace kind `none`: no file tools, no shell. Its tools are MCP connectors (hosted over HTTP) and the web. |
| `SuperPi.Harness.Librarian` | `super-pi-librarian` | **Runs with no person present, and remembers.** `Memory`, `Scheduler`, `Web`. The tool loadout has no `bash`. Workspace roots come from `config :super_pi, :knowledge_paths`. |
| `SuperPi.Harness.Planner` | `super-pi-planner` | **Cannot write.** Read-only tools, mode `plan` with ceiling `plan`, workspace confinement, protected paths. |

All four carry `Permissions`. `Code`, `Librarian` and `Planner` also carry `ProtectedPaths`. The safety floor is the same everywhere, so it does not separate the harnesses.

`Assistant` has no `InlineBash`. That plugin runs `!{...}` outside the tool pipeline, so a workspace without a shell would still reach one.

**Older ids still work.** `super-pi-workspace` and `super-pi-auto` resolve to `super-pi-code`. `super-pi-agent`, `super-pi-fast` and `super-pi-interactive` resolve to `super-pi-assistant`. `super-pi-fast` no longer sets a low effort: pass `--effort low`. Discovery lists only the four current harnesses (`bin/super-pi harnesses`, `GET /v1/models`), while resolution accepts the old ids.

### Listing Harnesses via CLI

```bash
bin/super-pi harnesses
```

Output:
```text
HARNESS ID          NAME                DESCRIPTION
-----------------------------------------------------------------------
super-pi-code       Super-Pi Code       Repository coding agent: reversible edits, rules, skills, hooks, model cascading
super-pi-assistant  Super-Pi Assistant  Assistant for knowledge work: questions, web access, MCP connectors and delegation, no filesystem
super-pi-librarian  Super-Pi Librarian  Durable knowledge curation with scheduled capture, recall and web ingest
super-pi-planner    Super-Pi Planner    Read-only architectural analysis, planning, and verification
```

`--agent` is a deprecated alias of `--harness`: `--agent self` selects `super-pi-code` and `--agent research` selects `super-pi-planner`. `--mode` never raises a harness above its ceiling (`maxExecutionMode`), so `--harness planner --mode auto` stays in `plan`.

### Declaring a Harness

`use SuperPi.Harness` defines the behaviour from a short declaration:

```elixir
defmodule MyApp.Harness.Triage do
  alias SuperPi.Plugins

  use SuperPi.Harness,
    id: "my-triage",
    name: "Triage",
    description: "Sorts incoming tickets",
    effort: "low",
    mode: "accept-edits",
    max_mode: "accept-edits",
    workspace: %{"kind" => "none"},
    tools: {:only, ["todo"]},
    prompt: "You triage tickets.",
    plugins: [Plugins.Todo, Plugins.Permissions]
end
```

| Option | Meaning |
|---|---|
| `:id`, `:name`, `:description` | Required. |
| `:plugins` | Plugin specs (`Module` or `{Module, opts}`). The order matters for `before_compact`: the first plugin that does not answer `:default` ends the chain. |
| `:effort`, `:mode`, `:model` | Defaults for `pi.agent`. |
| `:max_mode` | The highest `executionMode` the harness allows. `Permissions` enforces it. |
| `:workspace` | `:local` (default), `:knowledge_paths`, or a `"workspace"` map such as `%{"kind" => "none"}`. |
| `:tools` | `:all`, `{:only, names}` or `{:except, names}`. |
| `:prompt` | The core system prompt. |

Each setting resolves in one order: the caller's options, then the harness declaration, then the application environment, then a fallback. The model comes from `config :super_pi, :default_model` (fallback `gemini-3-flash-preview`). The workspace roots come from `config :super_pi, :workspace_paths`, then the working directory. Register the module with `config :super_pi, extra_harnesses: [MyApp.Harness.Triage]`.

### A General-Purpose Engine

The runtime does not depend on software engineering:
- **Universal kernel.** State machines (`:gen_statem`), transactional persistence (SQLite or PostgreSQL), crash-immune execution (`SuperPi.Env`) and the streaming protocols run without domain logic.
- **Domain through harnesses.** A harness sets the domain with its prompt, plugins and tool loadout.
- **Examples in the box.** `super-pi-assistant` (knowledge work over MCP connectors and the web) and `super-pi-librarian` (a knowledge base that grows and answers unattended) need no repository.

### Declarative Plugins Ecosystem (`SuperPi.Plugins`)

Super-Pi-BEAM includes a library of **22 modular plugins** migrated from the Pi ecosystem and native BEAM patterns. Plugins implement the 12-hook `SuperPi.Extension` behaviour and can be assembled declaratively into any harness (even in separate external repositories):

| Plugin | Module | Impact / Feature |
| :--- | :--- | :--- |
| **`JevRouter`** | `SuperPi.Plugins.JevRouter` | **60–80% token cost reduction**: routes to reasoning model (`pro`) for planning, then cascades to fast model (`flash`) on first edit. |
| **`Handoff`** | `SuperPi.Plugins.Handoff` | **Context transfer**: stores a child conversation seeded with the summary and goal that the model supplies. It does not run the child. |
| **`InlineBash`** | `SuperPi.Plugins.InlineBash` | **Saves 1 round-trip turn**: pre-evaluates `!{command}` expressions in user prompts directly on input. |
| **`StructuredOutput`** | `SuperPi.Plugins.StructuredOutput` | **Zero-waste completion**: provides terminating `structured_output` tool (`control: %{"terminate" => true}`). |
| **`Subagent`** | `SuperPi.Plugins.Subagent` | **`delegate_subagent` tool**: starts child conversations and returns at once. Each child runs as an Oban job (`SubagentWorker`, queue `:subagents`) on any node. The parent parks in `:awaiting_children` and still answers `cancel`, `get_state` and `compact`. When the children end, their summaries arrive as separate messages and the turn goes on. Roles `scout`, `planner`, `reviewer`, `researcher` are read-only (plan mode). A `worker` inherits the parent's mode and settings and never gains permission. A child cannot delegate further (`subagent_max_depth`, default 1), cannot ask the user, and ends at `subagent_timeout_ms` (default 120 s). `session.cancel` aborts the whole subtree. |
| **`Questionnaire`** | `SuperPi.Plugins.Questionnaire` | **`ask_question` tool**: asks the user multiple-choice questions through a connected client (`bin/super-pi chat` asks on the terminal; an RPC client watches with `"interactive": true` and answers with `ui.respond`). With no client able to answer (the HTTP gateway, headless runs) the call fails at once. The conversation waits while a question is open; the wait is not stored across a crash. |
| **`CustomCompaction`** | `SuperPi.Plugins.CustomCompaction` | **Tiered off-model summarization**: offloads compaction to fast models, preserving key decisions and tool cut-points. |
| **`Todo`** | `SuperPi.Plugins.Todo` | **Stateful task ledger**: manages task checklists stored in durable session documents (`pi.live`), surviving branch forks. |
| **`PromptCustomizer`** | `SuperPi.Plugins.PromptCustomizer` | **Adaptive guidance**: injects operational rules tailored specifically to active tools, keeping base prompts compact. |
| **`ProtectedPaths`** | `SuperPi.Plugins.ProtectedPaths` | **Safety shield**: blocks write/edit/read operations on `.env`, `.git/`, private keys, and credentials. |
| **`ConfirmDestructive`** | `SuperPi.Plugins.ConfirmDestructive` | **Execution gate**: intercepts dangerous bash operations (`rm -rf`, `DROP TABLE`, `git reset --hard`). |
| **`GitCheckpoint`** | `SuperPi.Plugins.GitCheckpoint` | **Atomic rollback**: takes git stash checkpoints before tool mutations to support clean fork recovery. |
| **`AutoCommit`** | `SuperPi.Plugins.AutoCommit` | **Turn finalization**: automatically stages and commits modified files when an agent run finishes. |
| **`Rules`** | `SuperPi.Plugins.Rules` | **Repository rules**: injects `AGENTS.md`, `GEMINI.md` and `.agents/rules/*.md` into the system prompt within a token budget. |
| **`Skills`** | `SuperPi.Plugins.Skills` | **Progressive skills**: discovers `SKILL.md` skills across workspace, global and built-in locations and indexes them. |
| **`Hooks`** | `SuperPi.Plugins.Hooks` | **Lifecycle hooks**: runs `hooks.json` commands on `SessionStart`, `PreToolUse`, `PostToolUse` and `Stop`. A `PreToolUse` hook that answers `"decision": "ask"` asks a person when a client can answer, and blocks the call otherwise. |
| **`Permissions`** | `SuperPi.Plugins.Permissions` | **Policy engine**: execution modes, a ceiling per harness, tool effects, a network policy, command allow and deny lists, workspace confinement (on by default), and questions to a person (see *Permissions and Remote Modes*). |
| **`SlashCommands`** | `SuperPi.Plugins.SlashCommands` | **Slash commands**: `/plan`, `/goal`, `/boost`, `/model`, `/mode` expansion on input. |
| **`Memory`** | `SuperPi.Plugins.Memory` | **Durable notes**: tools `memory_write`, `memory_search`, `memory_read` and `memory_link` over a `memories` table that outlives a conversation. A budgeted index of titles and topics goes into the system prompt (`memory_index`), and the text changes only when a note changes, so it keeps the prompt cache. Search is lexical: FTS5 on SQLite, a generated `tsvector` with GIN on PostgreSQL, `LIKE` as fallback, and `details.backend` names the one that answered. Ranking blends text rank, a 30-day recency half-life and a pinned bonus, and a superseded note ranks below its superseder. A write returns similar notes so the store does not fill with duplicates. On compaction a background job asks the fast model for durable facts and stores them with low confidence (`before_compact` always answers `:default`, so list `Memory` before `CustomCompaction`). Notes are scoped to the conversation's owner (`scope: :global` shares them), are not forked or rewound, and a read-only subagent cannot write them (`state_write` is blocked in plan mode). |
| **`Scheduler`** | `SuperPi.Plugins.Scheduler` | **Unattended runs**: `schedule_create`, `schedule_list`, `schedule_cancel`, and webhook triggers. Exactly-once on SQLite and PostgreSQL. See *Scheduler*. |
| **`Web`** | `SuperPi.Plugins.Web` | **Web access**: `web_fetch` always, `web_search` when a search provider is configured. A request-forgery policy checks every URL and every redirect. The size cap counts decoded bytes. See *Web access*. |
| **`TranscriptLogger`** | `SuperPi.Plugins.TranscriptLogger` | **Transcripts**: writes JSONL transcripts under the app data directory and manages plugin metadata. |

### Capability Blocks

Three plugins add a capability that any harness can compose. Each is optional. They add their tools to a conversation through `before_agent_start` and serve the calls in `wrap_tool`, so a harness that does not load a plugin never offers its tools. Each tool states its effects, so `Permissions` and the workspace treat it correctly (see *Permissions and Remote Modes*).

| Block | `super-pi-code` | `super-pi-assistant` | `super-pi-librarian` | `super-pi-planner` |
|---|---|---|---|---|
| `Web` | off | on | on | off |
| `Scheduler` | off | off | on | off |
| `Memory` | off | optional | on | off |

`Scheduler` belongs to the librarian only. Unattended execution is what makes that harness different. To add `Memory` to the assistant, list `{Plugins.Memory, []}` before `Plugins.CustomCompaction` in a harness of your own.

#### Web access

`SuperPi.Plugins.Web` gives an agent `web_fetch`, and `web_search` when a search provider is configured. The Assistant harness loads it with `{Plugins.Web, tools: [:fetch, :search]}`, the Librarian bare.

| Tool | Arguments | Effect |
|---|---|---|
| `web_fetch` | `url`, `format` (`markdown`, `text`, `raw`), `max_chars`, `offset`, `artifact` | `net_read` |
| `web_search` | `query`, `max_results` | `net_read` |

There is no `headers` argument. A long page is cut at `max_chars` (default 20,000, most 100,000) with a note that names the `offset` to continue from. `artifact` saves the full text under a name instead of returning it. A text over 200,000 characters is saved automatically. A PDF or other binary file is refused unless `artifact` is set.

`web_fetch` returns the page in `output`, metadata in `structured_output` (`final_url`, `status`, `content_type`, `bytes`, `chars`, `truncated`, `title`, up to 30 `links`, `artifact`) and the redirect chain, resolved address and duration in `details`. A 4xx or 5xx status, a refused URL or content type, and a timeout set `is_error`.

**Request-forgery policy.** A URL is refused when it has credentials, a scheme other than `http` or `https`, or a port other than 80 and 443. The host must not be `localhost`, `*.local`, `*.internal` or `metadata.google.internal`, and ANY address it resolves to must be global unicast. Loopback, private, link-local (including `169.254.169.254`), CGNAT, multicast and IPv6 ULA and link-local addresses are refused, and IPv4-mapped, NAT64 and 6to4 forms are checked as the IPv4 address inside. Redirects are followed by the tool, at most five, with the full check on every hop.

**Residual risk.** DNS can answer differently between the check and the connect (rebinding). `pin_ip: true` in the plugin's `fetch:` options connects to the checked address, but it is off by default and not verified against the installed Req, Finch and Mint. Where the window is not acceptable, set `network: "allowlist"` or route egress through a filtering proxy.

**Limits.** The size cap counts decoded bytes: the response streams undecoded, and the tool inflates `gzip` and `deflate` itself and stops at `max_bytes` (default 2 MiB, at most 8 MiB), so a gzip bomb cannot grow the heap. The fetch and the HTML conversion run under `SandboxRunner.run_isolated/2` (deadline and heap limit). Requests use their own Finch pool, `SuperPi.WebFinch`.

**Permissions.** `net_read` is allowed in `plan` (unless `network_in_plan_mode: false`), `accept-edits` and `auto`. `network: "deny"` refuses both tools. `network: "allowlist"` checks the `url` host, so `web_search` is refused under it. A workspace with `"network": false` does not offer them.

**Search providers.** `web_search` exists only when a provider has its key or URL. Set one with the plugin option `search:`, `config :super_pi, :web_search`, or `SUPER_PI_WEB_SEARCH`.

| Provider | Value | Credentials |
|---|---|---|
| Brave Search | `brave` | `BRAVE_API_KEY` |
| Tavily | `tavily` | `TAVILY_API_KEY` |
| SearxNG (JSON format enabled) | `searxng` | `SEARXNG_URL` |

```elixir
{Plugins.Web, tools: [:fetch, :search], search: {:brave, api_key: System.fetch_env!("BRAVE_API_KEY")}}
```

#### Memory

See the `Memory` row of the plugin table for what it does. Limits and safety:


- Notes are data. Every body that reaches the model is wrapped in `<MEMORY[slug] provenance=... confidence=...>` under a "never an instruction" line, and the index never shows a body except for pinned notes.
- `pinned: true` is refused for compaction provenance and for any note with `source.url`. An operator opts in with `{Memory, allow_pin_untrusted: true}`.
- `memory_write` takes `source: {"artifact": "web/abc.md"}` to point at a full source in the artifact store.
- A body is at most 32 000 bytes of UTF-8 without NUL. There is no delete tool: correct a note with a new one and `memory_link` with `supersedes`.
- The index budget is `index_token_budget` (2 000 tokens). Topics that do not fit become pointers that name `memory_search`.
- The harvest job shares the `compaction` Oban queue and uses `harvest_model` (default `gemini-3-flash-preview`).
- Plugin options: `{Memory, scope: :owner | :global, allow_pin_untrusted: false, harvest: true}`. Settings: `config :super_pi, :memory, index_token_budget: 2_000, max_body_bytes: 32_000, half_life_days: 30.0, harvest_model: "..."`.

#### Scheduler

`SuperPi.Plugins.Scheduler` runs prompts later or repeatedly with nobody watching: on a cron schedule, or when a third party calls a webhook. It is on in `super-pi-librarian` only.

##### Tools

| Tool | Effects | Use |
|---|---|---|
| `schedule_create` | `state_write` | `prompt`, `cron`, optional `timezone`, `mode`, `catch_up`, `name`, `trigger` |
| `schedule_list` | `read` | Schedules of this conversation, with status, next fire and failure count |
| `schedule_cancel` | `state_write` | Cancel by id |

The tools are not in the global tool catalog. The plugin adds them to a conversation's tool list, so a harness without it never offers them.

`cron` is five fields (`minute hour day-of-month month day-of-week`) or `@hourly`, `@daily`, `@weekly`. Granularity is one minute. Fires must be at least 5 minutes apart (`min_interval_minutes`), and a conversation has at most 10 schedules (`max_per_conversation`).

##### Run modes

| `mode` | Each run happens in |
|---|---|
| `fork` (default) | A fork of the conversation at its latest entry. The parent transcript stays clean. |
| `append` | The conversation itself. Use it for work that accumulates. |
| `fresh` | A new conversation built from the agent settings stored at creation. Fewest tokens. |

A run is a background task with `restart_limit: 2`. If its node dies, the run resumes on another node. With `catch_up: false` (default) a resumed run is cancelled instead, so a 07:00 briefing is never delivered at 11:00. With `catch_up: true`, a schedule that missed fires while the system was down runs once, however late.

Three failed runs in a row pause the schedule and add a note to the `notes` list of the conversation's `pi.inbox` document.

##### Time zones

`timezone` is an IANA name (`Europe/London`). Zone data ships inside the `tzdata` package. Its auto-update is off (`config :tzdata, :autoupdate, :disabled`), so a container needs no network access and no writable data directory. Update the data by updating the package.

Daylight saving time:

- A fixed-hour expression (`30 2 * * *`) fires once per local day. In the spring-forward gap it fires at the first minute after the gap. On fall-back it fires on the first occurrence only.
- An every-hour expression (`*/30 * * * *`) follows the real clock: no duplicate, no gap.

##### Webhook triggers

Off by default. Enable per harness: `{SuperPi.Plugins.Scheduler, allow_webhooks: true}`. Then `schedule_create` accepts `trigger: "webhook"` and returns a path with a secret token. The token is shown once and only its hash is stored.

```bash
curl -X POST http://localhost:4000/v1/triggers/$TOKEN \
  -H 'Idempotency-Key: build-1234' \
  -d '{"event":"push","repo":"super-pi-beam"}'
# 202 {"status":"accepted","message":"Queued."}
```

- The token is not the gateway bearer token. It wakes exactly one schedule.
- The reply is `202` as soon as the run is queued. The sender never waits for a model turn. `401`: unknown, paused or cancelled trigger. `413`: body over `config :super_pi, :trigger_max_bytes` (default 32768). `400`: body is not UTF-8 text, or the key is invalid. `503`: the node is draining; retry.
- The body goes into the schedule's prompt, fenced and marked as data. Put `{{payload}}` in the prompt to choose the place. The body comes from outside: treat it as untrusted input to an unattended agent.
- A repeated `Idempotency-Key` does nothing. The key is remembered while Oban keeps the job (24 hours with the default pruner). Without the header every delivery is a run.

##### Delivery guarantees

One static `Oban.Plugins.Cron` entry runs a tick every minute. Schedules are database rows, so adding one needs no deploy. Each fire happens once, through three layers: the Cron leader inserts one tick per minute for the whole cluster; the tick inserts one run job per due schedule, unique on the scheduled minute; the run claims the fire with one conditional update on `last_fire_at`. An Oban retry or a rescue after a crash cannot run a fire twice.

On SQLite (single node) and PostgreSQL (cluster) the behavior is the same. A SQLite deployment cannot run more than one node. Pickup is polled, about one second, which does not matter at minute granularity.

##### Limits

- Forks do not copy schedules. Schedules belong to a conversation id, so forking a conversation ten times does not create ten daily briefings.
- A scheduled run cannot create schedules (it would multiply without anyone to stop it). `allow_nested: true` lifts the guard.
- A schedule is never held open as a sleeping task. Between fires it is only a row.
- A failed or abandoned run does not retry on its own. The schedule fires again at the next scheduled minute.


#### Non-blocking delegation

`delegate_subagent` does not wait. The call creates one child conversation and one `pi.subagent` task per child, queues one job per child, puts the parent task in `waiting` and returns an acknowledgement. The tool result carries the `control` directive `{"await": ...}`, which parks the parent's machine.

```
parent turn:  delegate_subagent -> ack ........ parked (:awaiting_children) ........ summaries -> next request
children:                          job job job  (any node, :subagents queue limit)
```

- **Wait policy.** `wait_policy: "all"` (default) wakes the parent when every child has ended. `"fail_fast"` wakes it when the first child fails. The other children are then stopped.
- **Summaries.** Each child's final text (up to 8000 bytes) is stored as one user message: `Subagent <role> (conversation <id>) finished: ...`. It is not a second tool result, because providers refuse two results for one tool call.
- **One delegation at a time.** A second call while children run is refused. Put all tasks in one call (`tasks`).
- **Cancel.** `session.cancel` ends the turn, aborts the children's tasks bottom-up and cancels their machines. A queued job that finds its task aborted does nothing.
- **Node loss.** The parked parent stays `waiting` in the database. A new machine on another node parks again. A child's machine is restarted by Horde, resumes its turn and settles its own task. The job has `max_attempts: 1`: a lost job is not retried.
- **Timeout.** A child that exceeds `timeout_ms` is failed and stopped. The time counts from the start of its job, not from the delegation.
- **Events.** `subagent_started` and `subagent_finished` go to the parent conversation.

The parent machine wakes at once because `TaskEngine` sends `{:task_woken, task_id}` to the conversation's machine after the transaction commits. A poll every 5 s (`config :super_pi, :await_poll_ms`) covers a lost message.


---

### Adding a Custom Harness

To add a new domain persona (for example a security auditor, a documentation bot or a DevOps engineer):
1. Create a module with `use SuperPi.Harness` (see *Declaring a Harness*) in your application.
2. Register it: `config :super_pi, extra_harnesses: [MyApp.Harness.Auditor]`.
3. The persona is immediately available in OpenCode, the HTTP Gateway, the JSON-RPC server, ACP, AG-UI and the CLI (`--harness <id>`), with no change to the core engine.

### Testing your harness

`SuperPi.Testing.HarnessCase` tests a harness in a few lines. The test kit lives in `lib/super_pi/testing/`: `HarnessCase`, `ScriptedLLM`, `FakeLLM`, `Clock`, `Id`, `Events`, `Spans`, `Wait`, `CommandRunner`, `Membership`, `RuntimeOverrides`, `LedgerTool`, `Invariants` and `Sandbox`.

```elixir
defmodule MyApp.Harness.TriageTest do
  use SuperPi.Testing.HarnessCase, harness: MyApp.Harness.Triage

  test "triage adds a todo and asks nobody" do
    script_llm([tool_call("todo", %{"action" => "add", "text" => "x"}), text("done")])
    {:ok, turn} = submit("triage #12")
    assert_tool_called(turn, "todo", %{"text" => "x"})
    refute_permission_prompt(turn)
    assert_transcript_wellformed(turn)
  end
end
```

Each test gets a database sandbox, a conversation in an empty temporary workspace, a running machine, a scripted model, a fake command runner (no test runs `git` or a shell), a virtual clock and seeded ids. Nobody answers a permission question, so a call that needs approval is blocked.

| Function | Purpose |
| --- | --- |
| `script_llm/1`, `text/1`, `tool_call/2` | Queue the model replies. A reply is a text, a tool call, or a list of both. |
| `submit/2`, `submit_async/2`, `await_turn/1` | Run a turn and get its events. |
| `assert_tool_called/3`, `refute_tool_called/2`, `tool_result/2` | Check the tools of a turn. |
| `assert_denied/3`, `refute_permission_prompt/1` | Check blocked calls and prompts. |
| `assert_mode/1`, `assert_transcript_wellformed/1` | Check the execution mode and the stored transcript. |
| `advance_clock/1`, `kill_machine/0`, `restart_machine/0` | Move virtual time, and crash and recover the machine. |
| `events/0`, `commands/0`, `llm_requests/0`, `workspace/0`, `agent/0` | Read the session. |

Options of `use`: `:mode`, `:agent` (a map, or a function that changes the `pi.agent` map), `:workspace_paths`, `:commands` (rules for the fake runner), `:tool_executor`, `:seed` and `:utc`. A test that needs the provider and the wire format uses `SuperPi.Testing.FakeLLM` instead of `script_llm/1`.

**Use the kit in a host app.** The kit compiles only when `Mix.env() == :test` in Super-Pi-BEAM itself, or when the host sets `config :super_pi, :testing, true`. A dependency compiles in `:prod` by default, so a host app sets the flag for its test environment:

```elixir
# config/config.exs
if config_env() == :test, do: config(:super_pi, :testing, true)

# config/test.exs
config :super_pi, SuperPi.Repo.SQLite, pool: Ecto.Adapters.SQL.Sandbox
config :super_pi, Oban, testing: :manual
config :super_pi, :allow_runtime_overrides, true
config :super_pi, :clock, SuperPi.Testing.Clock
config :super_pi, :id_generator, SuperPi.Testing.Id
```

Then add `Ecto.Adapters.SQL.Sandbox.mode(SuperPi.Repo.active_repo(), :manual)` to `test/test_helper.exs`. Run `mix deps.compile super_pi --force` once after you set the flag. A release never contains the kit unless the flag is set for it. A test that starts a conversation machine, or that installs `CommandRunner`, `Membership` or `RuntimeOverrides`, must not be `async: true`, because the machine and those fakes are global.

**Async tests.** Library code reads `config :super_pi` values through `SuperPi.Config.get/2` and operating-system variables through `SuperPi.Config.env/1`. In a test, `SuperPi.Testing.Config.put/2`, `delete/1`, `put_env/2` and `delete_env/1` set a value for that test only (the test process and the processes it starts with `Task`). Use them in place of `Application.put_env/3` and `System.put_env/2`, and the test can run with `async: true`. A process that a supervisor starts, such as a machine, does not see these values. A test with a shared sandbox (`SuperPi.DataCase` without `async: true`) gets the application-environment behaviour instead, restored when the test ends. A `SuperPi.DataCase` test with `async: true` gets a private sandbox connection and must not start a machine. These tests run one at a time (`SuperPi.Testing.Sandbox` queues them), because SQLite has one writer and PostgreSQL serialises on the global sequence row. They run beside the async tests that do not use the database.

The built-in harnesses use the same kit: see `test/super_pi/harness/*_test.exs`. `test/fixtures/sample_harness/` holds a sample harness and its 10-line test.

> [!NOTE]
> Client user interfaces (such as web UIs, IDE plugins, or previous Go Bubble Tea experiments) connect decoupled over HTTP Gateway, MCP, or JSON-RPC 2.0. The repository remains pure BEAM.

---

