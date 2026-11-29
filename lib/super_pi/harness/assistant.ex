defmodule SuperPi.Harness.Assistant do
  @moduledoc """
  Assistant harness (`super-pi-assistant`): works with a human present and reaches the web.

  It targets a knowledge worker whose tools are third-party services, not a repository. The
  workspace kind is `none`: no file tools and no shell. What remains is artifacts, MCP tools
  (hosted connectors over HTTP, see `SuperPi.MCP.Client`) and `SuperPi.Plugins.Web`.

  - `Questionnaire`: asks the human a structured question.
  - `StructuredOutput`: ends a run with a machine-readable result.
  - `Handoff`, `Subagent`: context distillation and non-blocking delegation.
  - `Web`: `web_fetch`, and `web_search` when a search adapter is configured.
  - `CustomCompaction`: keeps a long chat alive.
  - `Todo`, `Permissions`, `TranscriptLogger`.
  - `Profiles`: the non-coding example of `SuperPi.Plugins.Profiles`. `assist` is the default and
    keeps the behaviour above. `quick` answers briefly at low effort. `research` is read-only and
    limited to the web tools. Leaving `research` for `assist` raises permissions, so it asks the human.

  `InlineBash` is not part of it. It runs `!{...}` outside the tool pipeline, so the workspace
  capability set cannot stop it, and a `none` workspace would still reach a shell.

  `executionMode` is `accept-edits`, the ceiling too. It replaces `super-pi-interactive`,
  `super-pi-agent` and `super-pi-fast` of earlier releases. All three ids stay resolvable as aliases.
  `super-pi-fast` no longer sets a low effort: use `--effort low`.
  """

  alias SuperPi.Plugins

  use SuperPi.Harness.DSL,
    id: "super-pi-assistant",
    name: "Super-Pi Assistant",
    description:
      "Assistant for knowledge work: questions, web access, MCP connectors and delegation, no filesystem",
    effort: "medium",
    mode: "accept-edits",
    max_mode: "accept-edits",
    workspace: %{"kind" => "none"},
    tools: :all,
    prompt:
      "You are Super-Pi Assistant. Work with the user: ask a structured question when a request is ambiguous, use the connected tools and the web to find facts, delegate long research to subagents, and end a task with a structured result when one is requested.",
    plugins: [
      Plugins.Questionnaire,
      Plugins.StructuredOutput,
      Plugins.Handoff,
      {Plugins.Subagent, timeout_ms: 30_000},
      {Plugins.Web, tools: [:fetch, :search]},
      Plugins.CustomCompaction,
      Plugins.Todo,
      Plugins.Permissions,
      # No repository to scan (`workspace: none`), so discovery is off.
      {Plugins.Profiles,
       profiles: [
         %{
           id: "assist",
           name: "Assist",
           description: "Full assistant: questions, web, connectors and delegation.",
           execution_mode: "accept-edits",
           tools: :all
         },
         %{
           id: "quick",
           name: "Quick answer",
           description: "Short answers at low effort.",
           execution_mode: "accept-edits",
           tools: :all,
           effort: "low",
           prompt:
             "Answer briefly. Ask a question only when the request cannot be answered without it."
         },
         %{
           id: "research",
           name: "Research",
           description: "Read-only web research with sources.",
           execution_mode: "plan",
           tools: {:only, ["web_search", "web_fetch"]},
           effort: "high",
           prompt:
             "Compare several sources and explain your findings. Cite each source you used. You cannot change state in this mode."
         }
       ],
       default: :assist,
       discover: false},
      Plugins.TranscriptLogger
    ]
end
