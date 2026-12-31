defmodule SuperPi.Plugins.SlashCommands do
  @moduledoc """
  Fallback Slash-Command Expansion Plugin (`SuperPi.Extension` behaviour).

  Intercepts `on_input/2` unless `"disableSlashCommands" => true` is set (`--disable-slash-commands`):
  - `/plan <task>` — Selects read-only Plan, optionally submitting a task.
  - `/goal <task>` — Rewrites prompt into autonomous thorough completion mode and enables goal verification.
  - `/boost <task>` — Enables deep multi-perspective reasoning and architectural verification.
  - `/model <model_id>` — Updates `pi.agent` model and handles command without calling LLM (`:handled`).
  - `/mode <auto|accept-edits|plan>` — Updates `pi.agent` `executionMode` (`:handled`).
  """

  use SuperPi.Extension

  @impl true
  def lifecycle_effects, do: []

  def id, do: "slash_commands"
  def name, do: "Interactive Slash Commands"

  def description,
    do: "Expands slash commands (/plan, /goal, /boost, /model, /mode) into runtime directives"

  alias SuperPi.Durable.{Doc, Storage}
  alias SuperPi.Plugins.Permissions

  @impl true
  def on_input(input, ctx) do
    agent_cfg = Doc.snapshot("conversation", ctx.conversation_id, "pi.agent") || %{}

    if Map.get(agent_cfg, "disableSlashCommands", false) == true do
      :continue
    else
      dispatch_command(String.trim(input), agent_cfg, ctx)
    end
  end

  defp dispatch_command("/model " <> rest, _agent_cfg, ctx) do
    Storage.configure_agent!(ctx.conversation_id, %{"model" => String.trim(rest)})
    :handled
  end

  defp dispatch_command("/mode " <> rest, agent_cfg, ctx) do
    handle_mode_command(rest |> String.trim() |> String.downcase(), agent_cfg, ctx)
  end

  defp dispatch_command("/plan", _agent_cfg, ctx), do: handle_plan_command("", ctx)

  defp dispatch_command("/plan " <> rest, _agent_cfg, ctx),
    do: handle_plan_command(String.trim(rest), ctx)

  defp dispatch_command("/goal " <> rest, _agent_cfg, ctx) do
    goal = String.trim(rest)

    Storage.configure_agent!(ctx.conversation_id, %{
      "goalVerification" => true,
      "goal" => goal
    })

    expanded =
      "[MODE: GOAL] Execute this task thoroughly until the goal is 100% verified and complete:\n" <>
        goal

    {:transform, expanded, []}
  end

  defp dispatch_command("/boost " <> rest, _agent_cfg, _ctx) do
    expanded =
      "[MODE: BOOST] Apply deep architectural reasoning, multiple perspectives, and rigorous verification:\n" <>
        String.trim(rest)

    {:transform, expanded, []}
  end

  defp dispatch_command(_other, _agent_cfg, _ctx), do: :continue

  defp handle_mode_command(new_mode, _agent_cfg, _ctx)
       when new_mode not in ["auto", "accept-edits", "plan"] do
    {:error, "Unknown permission mode #{inspect(new_mode)}."}
  end

  defp handle_mode_command(new_mode, agent_cfg, ctx) do
    if Permissions.rank_of(new_mode) >
         Permissions.rank_of(agent_cfg["maxExecutionMode"] || "auto") do
      {:error, "Permission mode exceeds this harness's ceiling."}
    else
      Storage.configure_agent!(ctx.conversation_id, %{"executionMode" => new_mode})
      :handled
    end
  end

  defp handle_plan_command(rest, ctx) do
    changes = %{"executionMode" => "plan", "dangerouslySkipPermissions" => false}
    Storage.configure_agent!(ctx.conversation_id, changes)
    if rest == "", do: :handled, else: {:transform, rest, []}
  end
end
