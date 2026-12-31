defmodule SuperPi.Plugins.Permissions do
  @moduledoc """
  Permissions, Execution Modes, & Workspace Confinement Plugin (`SuperPi.Extension` behaviour).

  Enforces execution modes and workspace boundaries:
  - **`dangerouslySkipPermissions: true`**: Auto-approves all tool executions without prompting.
  - **`executionMode: "plan"`**: Allows read-only inspection tools (`read`, `grep`, `find`, `ls`, `tool_search`),
    tools whose only effect is `read`, and network reads (see Tool effects). Blocks everything else
    (`write`, `edit`, `bash`, state changes).
  - **`executionMode: "accept-edits"`**: Allows `read`, `write`, `edit`, `grep`, `find`, `ls` inside trusted workspaces
    and checks `permissions.allow` (`command(...)` entries in `settings.json`) for `bash` commands.
  - **`allowNonWorkspaceAccess`**: Defaults to `false`. File tools may only touch `workspacePaths` and
    `trustedWorkspaces`. Set it to `true` to lift the confinement.

  ## Tool effects

  A tool declares what a call does (`SuperPi.Tools.effects/2`): `read`, `fs_write`, `exec`,
  `net_read`, `net_write`, `state_write`. The decision is a pure function of effects, mode and policy
  (`decide/4`):

  | Effects | `plan` | `accept-edits` | `auto` |
  |---|---|---|---|
  | only `read` | allow | allow | allow |
  | `net_read`, with `read` | allow unless `network_in_plan_mode: false` | allow | allow |
  | `state_write`, with `read` and `net_read` | block | allow | allow |
  | `fs_write`, `exec`, `net_write`, or no declared effects | block | block (the `write` and `edit` tools and allowed shell commands excepted) | allow |

  Network policy keys, orthogonal to the mode: `network: "allow" | "allowlist" | "deny"` (default
  `"allow"`) and `network_in_plan_mode` (default `true`). `deny` refuses every tool with a network
  effect. `allowlist` allows a call whose `url` argument has a host in `networkAllowHosts` (an entry
  matches the host and its subdomains) and refuses a call without one.

  A harness can set `maxExecutionMode` in `pi.agent`. A mode above it is lowered to it (`clamp_mode/1`).

  ## Policy

  Policy is data. It merges, lowest priority first, from:

  1. `config :super_pi, :permissions, ...` (keys such as `allowNonWorkspaceAccess`, `permissions`)
  2. `<app data dir>/settings.json`
  3. the session's `settingsOverride`

  `permissions.deny` and `permissions.allow` hold `command(...)` patterns. A `deny` match blocks
  a shell command in every mode. `allow` opens commands in `accept-edits` mode.

  ## Modes for remote callers

  A Gateway, RPC or MCP caller can request a mode. `remote_mode/1` limits the request:

      config :super_pi, :permissions,
        remote_default_mode: "accept-edits",
        remote_max_mode: "accept-edits"

  A request may select any mode up to `remote_max_mode` (`plan` < `accept-edits` < `auto`).
  The ceiling defaults to the default mode, so a request can only tighten the mode unless
  config raises the ceiling. `sanitize_remote_agent/1` also removes keys that would let a
  remote caller lift the policy (`dangerouslySkipPermissions`, `settingsOverride`, paths).
  """

  use SuperPi.Extension

  require Logger

  @impl true
  def lifecycle_effects, do: []

  def id, do: "permissions"
  def name, do: "Execution Permissions & Workspace Boundary Shield"

  def description,
    do:
      "Enforces execution modes (plan, auto, accept-edits), command allowlists, and workspace boundary confinement"

  alias SuperPi.CommandRules
  alias SuperPi.Discovery
  alias SuperPi.Durable.Doc
  alias SuperPi.ExecutionMode
  alias SuperPi.UI.PermissionPrompt

  @command_tools ~w(bash sh terminal run_command exec)

  @read_only_tools ["read", "grep", "find", "ls", "tool_search"]
  @edit_tools ["write", "edit"]
  @path_tools [
    "read",
    "write",
    "edit",
    "grep",
    "find",
    "ls",
    "read_file",
    "write_file",
    "edit_file",
    "search_files",
    "find_files",
    "list_dir",
    "list_directory"
  ]
  @list_tools ["grep", "find", "ls", "search_files", "find_files", "list_dir", "list_directory"]
  @max_symlink_hops 40
  @remote_forbidden_keys [
    "toolProviders",
    "pluginToolNames",
    "modeProviders",
    "toolPolicy",
    "sessionMode",
    "profile",
    "profilePolicy",
    "profiles",
    "profilesConfig",
    "commandRulesScope",
    "workspaceApprovalScope",
    "approvedWorkspacePaths",
    "dangerouslySkipPermissions",
    "maxExecutionMode",
    "settingsOverride",
    "workspacePaths",
    "appDataDir",
    "globalConfigDir"
  ]

  @doc """
  Returns the mode that a remote caller gets for a request.

  `requested` is the mode that the caller asked for, or `nil`. An unknown or missing value gives
  `remote_default_mode`. A value above `remote_max_mode` is lowered to it.
  """
  @spec remote_mode(term()) :: String.t()
  def remote_mode(requested \\ nil) do
    default = policy_mode(:remote_default_mode, "accept-edits")
    ceiling = policy_mode(:remote_max_mode, default)
    mode = normalize_mode(requested) || default
    if rank_of(mode) <= rank_of(ceiling), do: mode, else: ceiling
  end

  @doc """
  Removes the keys from a client-supplied agent map that would lift the permission policy,
  and limits `executionMode` with `remote_mode/1`.
  """
  @spec sanitize_remote_agent(map()) :: map()
  def sanitize_remote_agent(agent) when is_map(agent) do
    agent = Map.drop(agent, @remote_forbidden_keys)

    case Map.fetch(agent, "executionMode") do
      {:ok, requested} -> Map.put(agent, "executionMode", remote_mode(requested))
      :error -> agent
    end
  end

  @doc """
  Sets `executionMode` in `agent_cfg` for a remote caller and limits `maxExecutionMode` to the
  remote ceiling.

  With `requested` of `nil`, the harness default is limited to the ceiling. A harness default
  that is not a permission mode (for example `"interactive"`) is left as it is.
  """
  @spec apply_remote_mode(map(), term()) :: map()
  def apply_remote_mode(agent_cfg, requested) when is_map(agent_cfg) do
    agent_cfg |> limit_ceiling() |> put_remote_mode(requested)
  end

  # `/mode` and `switch_mode` stop at `maxExecutionMode`, so a remote session needs the remote ceiling there.
  defp limit_ceiling(agent_cfg) do
    remote = remote_mode("auto")
    current = Map.get(agent_cfg, "maxExecutionMode")

    if normalize_mode(current) != nil and rank_of(current) <= rank_of(remote),
      do: agent_cfg,
      else: Map.put(agent_cfg, "maxExecutionMode", remote)
  end

  defp put_remote_mode(agent_cfg, requested) do
    cond do
      normalize_mode(requested) != nil ->
        Map.put(agent_cfg, "executionMode", remote_mode(requested))

      normalize_mode(Map.get(agent_cfg, "executionMode")) != nil ->
        Map.put(agent_cfg, "executionMode", remote_mode(Map.get(agent_cfg, "executionMode")))

      true ->
        agent_cfg
    end
  end

  defp normalize_mode(mode), do: ExecutionMode.normalize(mode)

  @doc "Rank of a mode: `plan` 0, `accept-edits` 1, `auto` 2. An unknown mode ranks as `plan`, the strictest."
  @spec rank_of(term()) :: 0..2
  defdelegate rank_of(mode), to: ExecutionMode

  @doc """
  Lowers `agent_cfg["executionMode"]` to the harness ceiling `agent_cfg["maxExecutionMode"]`.
  A config without a ceiling, or with a mode at or below it, is returned as it is.
  """
  @spec clamp_mode(map()) :: map()
  defdelegate clamp_mode(agent_cfg), to: ExecutionMode, as: :clamp

  defp policy_mode(key, fallback) do
    case SuperPi.Config.get(:permissions, []) do
      cfg when is_list(cfg) or is_map(cfg) -> normalize_mode(Access.get(cfg, key)) || fallback
      _ -> fallback
    end
  end

  @impl true
  def before_tool(tool_name, args, ctx) do
    {agent_cfg, settings} = load_state(ctx)

    case evaluate(tool_name, args, agent_cfg, settings) do
      :allow ->
        :allow

      {:block, reason} ->
        {:block, reason}

      # A human can decide. The call goes on to `wrap_tool`, which runs in the tool task and asks.
      # Without a client to ask, the block stands, with the message it always had.
      {:prompt, reason, _risk} ->
        if PermissionPrompt.available?(Map.get(ctx, :conversation_id), settings),
          do: :allow,
          else: {:block, reason}
    end
  end

  @impl true
  def wrap_tool(tool_name, args, next, ctx) do
    {agent_cfg, settings} = load_state(ctx)

    case evaluate(tool_name, args, agent_cfg, settings) do
      {:prompt, reason, risk} -> prompt(tool_name, args, next, ctx, reason, risk)
      {:block, reason} -> %{"is_error" => true, "output" => reason}
      _ -> next.(args)
    end
  end

  defp load_state(ctx) do
    agent_cfg =
      (Doc.snapshot("conversation", ctx.conversation_id, "pi.agent") || %{}) |> clamp_mode()

    {agent_cfg, load_effective_settings(agent_cfg)}
  end

  defp prompt(tool_name, args, next, ctx, reason, risk) do
    fields = %{"tool_name" => tool_name, "arguments" => args, "reason" => reason, "risk" => risk}

    case PermissionPrompt.ask(ctx, fields) do
      :allow_once ->
        next.(args)

      :allow_always ->
        remember(ctx.conversation_id, tool_name, args, :allow)
        next.(args)

      :reject_always ->
        remember(ctx.conversation_id, tool_name, args, :deny)
        blocked_result(reason)

      # A refusal, no client, a timeout, a cancel and an unreadable answer all end the same way.
      _ ->
        blocked_result(reason)
    end
  end

  # The result of a call that was blocked: what the machine records for a `{:block, reason}`.
  defp blocked_result(reason) do
    %{
      "is_error" => true,
      "output" => "Blocked by extension: #{reason}",
      "structured_output" => nil,
      "details" => %{"blocked" => true}
    }
  end

  # `allow_always` and `reject_always` change the session's `settingsOverride` in `pi.agent`, never
  # `settings.json`. A remote caller cannot send `settingsOverride` (`sanitize_remote_agent/1`), so
  # answering a prompt is the only way it gets there, and only for this conversation.
  defp remember(conversation_id, tool_name, args, kind) do
    agent = Doc.snapshot("conversation", conversation_id, "pi.agent") || %{}

    case SuperPi.PluginTools.policy(tool_name, args, agent) do
      {:ok, policy} ->
        args = if policy[:command], do: Map.put(args, "command", policy.command), else: args
        override = Map.get(agent, "settingsOverride") || %{}
        perms = Map.get(override, "permissions") || %{}

        {key, entry} =
          case {kind, tool_name in @command_tools or is_binary(policy[:command])} do
            {:allow, true} -> {"allow", "command(#{String.trim(command_string(args))})"}
            {:deny, true} -> {"deny", "command(#{String.trim(command_string(args))})"}
            {:allow, false} -> {"allowTools", tool_name}
            {:deny, false} -> {"denyTools", tool_name}
          end

        perms = Map.update(perms, key, [entry], &Enum.uniq(List.wrap(&1) ++ [entry]))

        SuperPi.Durable.Storage.configure_agent!(conversation_id, %{
          "settingsOverride" => Map.put(override, "permissions", perms)
        })

        :ok

      {:error, reason} ->
        Logger.warning(
          "[Permissions] Skipping remembered #{kind} rule for #{tool_name}: #{inspect(reason)}"
        )

        :ok
    end
  end

  @doc """
  The decision for one call, as a pure function of the tool, its arguments, the agent config and
  the effective settings. `before_tool/3` loads the last two and decides through `evaluate/4`.

  The decision depends on the tool's effects (`SuperPi.Tools.effects/2`), the mode and the policy,
  and it never loosens as the mode rises (`plan` < `accept-edits` < `auto`).
  """
  @spec decide(String.t(), map(), map(), map()) :: :allow | {:block, String.t()}
  def decide(tool_name, args, agent_cfg, settings) do
    case evaluate(tool_name, args, agent_cfg, settings) do
      {:prompt, reason, _risk} -> {:block, reason}
      other -> other
    end
  end

  @doc """
  Like `decide/4`, with a third answer: `{:prompt, reason, risk}` for a block that a human may lift.
  Exactly two blocks are promptable: a shell command that is not in `permissions.allow`, and a tool
  that `accept-edits` does not allow by default (every MCP tool among them). A `permissions.deny`
  match, a mode block, a workspace boundary and a network policy block are never promptable.
  """
  @spec evaluate(String.t(), map(), map(), map()) ::
          :allow | {:block, String.t()} | {:prompt, String.t(), String.t()}
  def evaluate(tool_name, args, agent_cfg, settings) do
    with {:ok, policy} <- SuperPi.PluginTools.policy(tool_name, args, agent_cfg) do
      evaluate_policy(tool_name, args, agent_cfg, settings, policy)
    else
      {:error, reason} -> {:block, reason}
    end
  end

  defp evaluate_policy(tool_name, args, agent_cfg, settings, policy) do
    agent_cfg = ExecutionMode.enforce_policy(agent_cfg)
    raw_mode = Map.get(agent_cfg, "executionMode", "auto")

    eval = %{
      tool_name: tool_name,
      args: if(policy[:command], do: Map.put(args, "command", policy.command), else: args),
      agent_cfg: agent_cfg,
      settings: settings,
      policy: policy,
      raw_mode: raw_mode,
      mode: raw_mode |> to_string() |> String.trim() |> String.downcase(),
      effects: SuperPi.Tools.effects(tool_name, agent_cfg),
      skip_perms?: Map.get(agent_cfg, "dangerouslySkipPermissions", false) == true,
      command?: tool_name in @command_tools or is_binary(policy[:command])
    }

    with :continue <- check_tool_and_admin(eval),
         :continue <- check_mode_and_deny(eval),
         :continue <- check_workspace_and_network(eval) do
      resolve_execution_permission(eval)
    end
  end

  defp check_tool_and_admin(eval) do
    tool_policy = check_tool_policy(eval.tool_name, eval.agent_cfg)

    cond do
      tool_policy != :allow ->
        tool_policy

      eval.tool_name in permission_list(eval.settings, "denyTools") ->
        {:block, "Tool `#{eval.tool_name}` is blocked by `permissions.denyTools`."}

      # `PluginTools.declare/2` already limits these tools to `state_write`; check it again here.
      eval.policy[:administrative] == true and eval.effects == ["state_write"] ->
        :allow

      eval.skip_perms? ->
        :allow

      true ->
        :continue
    end
  end

  defp check_mode_and_deny(eval) do
    cond do
      eval.mode not in ["auto", "accept-edits", "plan"] ->
        {:block, "Execution mode `#{eval.raw_mode}` is not recognized or not permitted."}

      eval.command? and command_denied?(eval.args, eval.settings) ->
        {:block, "Command is blocked by `permissions.deny`."}

      eval.mode == "plan" and
          not plan_allowed?(eval.tool_name, eval.effects, eval.settings, eval.args) ->
        {:block, "Tool `#{eval.tool_name}` is blocked in `--mode plan` (read-only planning mode)."}

      true ->
        :continue
    end
  end

  defp check_workspace_and_network(eval) do
    paths_ok? =
      Enum.all?(eval.policy[:paths] || [], &path_in_workspace?(&1, eval.agent_cfg, eval.settings))

    boundary_ok? =
      allowed_by_workspace_boundary?(eval.tool_name, eval.args, eval.agent_cfg, eval.settings)

    cond do
      not paths_ok? or not boundary_ok? ->
        {:block,
         "Path access outside trusted workspaces is disabled (`allowNonWorkspaceAccess: false`). Request folder access if the harness supports it, or open it as a session workspace."}

      network_denied?(eval.effects, eval.args, eval.settings) ->
        {:block,
         "Network access is blocked by the `network` policy (`#{network_policy(eval.settings)}`)."}

      true ->
        :continue
    end
  end

  defp resolve_execution_permission(eval) do
    cond do
      eval.tool_name in @read_only_tools ->
        :allow

      eval.tool_name in @edit_tools and eval.mode in ["auto", "accept-edits"] ->
        :allow

      eval.command? ->
        resolve_command_permission(eval)

      safe_effects?(eval.effects) ->
        :allow

      eval.mode == "accept-edits" ->
        if eval.tool_name in permission_list(eval.settings, "allowTools"),
          do: :allow,
          else:
            {:prompt, "Tool `#{eval.tool_name}` is not allowed by default in mode `accept-edits`.",
             risk(eval.effects)}

      true ->
        :allow
    end
  end

  defp resolve_command_permission(eval) do
    if eval.mode == "auto" or approved_command?(eval.args, eval.settings, eval.policy) do
      :allow
    else
      {:prompt,
       "Command `#{command_string(eval.args)}` is not in `permissions.allow` under mode `#{eval.mode}`.",
       "high"}
    end
  end

  defp approved_command?(args, settings, policy) do
    if policy[:argv] do
      CommandRules.matches_argv?(
        policy.argv,
        permission_list(settings, "commandPrefixes"),
        "git_inspect"
      ) or
        command_allowed?(command_string(args), permission_list(settings, "allow"))
    else
      CommandRules.matches?(
        command_string(args),
        permission_list(settings, "commandPrefixes"),
        permission_list(settings, "allow")
      )
    end
  end

  @doc "The same policy used for execution also decides which tools can be offered. Argument-specific checks run at execution."
  def offered_tools(tools, agent) do
    settings = load_effective_settings(agent)
    Enum.filter(tools, &(tool_available(&1["name"], agent, settings) == :allow))
  end

  def tool_available(name, agent, settings \\ %{}) do
    agent = ExecutionMode.enforce_policy(agent)

    with :allow <- check_tool_policy(name, agent) do
      cond do
        name in permission_list(settings, "denyTools") ->
          {:block, "Tool is disabled by policy."}

        SuperPi.PluginTools.administrative?(name, agent) ->
          :allow

        agent["executionMode"] == "plan" and
            not plan_allowed?(name, SuperPi.Tools.effects(name, agent), settings, %{}) ->
          {:block, "Tool is blocked by the read-only permission mode."}

        true ->
          :allow
      end
    end
  end

  defp check_tool_policy(name, agent) do
    policy = agent["toolPolicy"] || %{}

    cond do
      policy["restrictToLoadout"] == true and
          not Enum.any?(agent["tools"] || [], &(&1["name"] == name)) ->
        {:block, "Tool #{name} is outside the harness loadout."}

      SuperPi.PluginTools.administrative?(name, agent) ->
        :allow

      not matches_filter?(name, policy["tools"]) ->
        {:block, "Tool #{name} is excluded by the active tool policy."}

      true ->
        :allow
    end
  end

  defp matches_filter?(_, filter) when filter in [nil, "all"], do: true
  defp matches_filter?(name, %{"only" => names}), do: name in names
  defp matches_filter?(name, %{"except" => names}), do: name not in names
  defp matches_filter?(_, _), do: false

  defp risk(nil), do: "high"

  defp risk(effects),
    do: if(Enum.any?(effects, &(&1 in ["exec", "net_write"])), do: "high", else: "medium")

  # What a tool with these effects may do in plan mode. Reading is always allowed. Reading the
  # network is allowed unless `network_in_plan_mode` is false, because a GET changes nothing.
  # A tool with no declared effects is never allowed, except the read-only names.
  defp plan_allowed?(tool_name, effects, settings, _args) do
    cond do
      tool_name in @read_only_tools ->
        true

      effects == nil ->
        false

      Enum.all?(effects, &(&1 == "read")) ->
        true

      Enum.all?(effects, &(&1 in ["read", "net_read"])) ->
        Map.get(settings, "network_in_plan_mode", true) != false

      true ->
        false
    end
  end

  # Effects that need no prompt in `accept-edits` and `auto`: they read, change Super-Pi state, or
  # read the network. A write to the filesystem, a command, a network write and a tool with no
  # declared effects are not here.
  defp safe_effects?(nil), do: false

  defp safe_effects?(effects),
    do: Enum.all?(effects, &(&1 in ["read", "state_write", "net_read"]))

  @doc "The effective `network` policy: `\"allow\"` (default), `\"allowlist\"` or `\"deny\"`."
  @spec network_policy(map()) :: String.t()
  def network_policy(settings) do
    case Map.get(settings, "network") do
      p when p in ["allow", "allowlist", "deny"] -> p
      _ -> "allow"
    end
  end

  # `deny` refuses every tool with a network effect. `allowlist` allows a call whose `url` host is
  # in `networkAllowHosts` (an entry matches the host and its subdomains) and refuses a call with no URL.
  defp network_denied?(effects, args, settings) do
    cond do
      effects == nil or not Enum.any?(effects, &(&1 in ["net_read", "net_write"])) ->
        false

      true ->
        case network_policy(settings) do
          "allow" -> false
          "deny" -> true
          "allowlist" -> not host_allowed?(args, Map.get(settings, "networkAllowHosts", []))
        end
    end
  end

  defp host_allowed?(args, hosts) when is_list(hosts) do
    url = Map.get(args, "url") || Map.get(args, :url)

    with true <- is_binary(url),
         %URI{host: host} when is_binary(host) <- URI.parse(url) do
      host = String.downcase(host)

      Enum.any?(hosts, fn h ->
        h = String.downcase(to_string(h))
        host == h or String.ends_with?(host, "." <> h)
      end)
    else
      _ -> false
    end
  end

  defp host_allowed?(_args, _hosts), do: false

  defp command_string(args) do
    Map.get(args, "command") || Map.get(args, "cmd") ||
      Map.get(args, "CommandLine") || Map.get(args, :command) ||
      Map.get(args, :cmd) || Map.get(args, "script") || Map.get(args, :script) || ""
  end

  defp permission_list(settings, key) do
    case Map.get(settings, "permissions") do
      %{} = p -> Map.get(p, key, []) || []
      _ -> []
    end
  end

  defp command_denied?(args, settings) do
    cmd = command_string(args)
    denied = permission_list(settings, "deny")

    is_binary(cmd) and
      (command_matches?(cmd, denied) or parsed_command_denied?(cmd, denied))
  end

  # Literal quoting can join words (git f''etch). Check the parsed argv as well as the raw
  # command so the same normalization used for approvals cannot hide a denied command.
  defp parsed_command_denied?(command, denied) do
    case CommandRules.commands(command) do
      {:ok, segments} -> Enum.any?(segments, &command_matches?(Enum.join(&1, " "), denied))
      :error -> false
    end
  end

  @doc """
  Checks whether a shell command matches any `command(...)` pattern in `settings.json`'s `permissions.allow` list.
  Matches exact commands or literal prefixes. For an `&&` chain, every command must match.
  Other shell syntax requires an exact whole-command approval.
  """
  def command_allowed?(cmd_str, allow_list) when is_binary(cmd_str) and is_list(allow_list) do
    CommandRules.matches?(cmd_str, [], allow_list)
  end

  def command_allowed?(_cmd_str, _allow_list), do: false

  # Deny matching is conservative. The command and each pattern are cut into words at whitespace,
  # shell operators, quotes, `$(`, backticks, `/` and braces. A deny pattern matches when its
  # words appear in a row anywhere in the command. So `command(curl)` blocks `curl x`, `sudo curl x`,
  # `/usr/bin/curl x`, `echo hi && curl x`, `$(curl x)` and `bash -c 'curl x'`. It also blocks
  # `echo curl`. It does not block `curlish`. This is a guard against mistakes, not a sandbox.
  defp command_matches?(cmd, deny_list) when is_binary(cmd) and is_list(deny_list) do
    words = command_words(cmd)

    Enum.any?(deny_list, fn
      "command(" <> rest ->
        pattern = rest |> String.trim_trailing(")") |> command_words()
        pattern != [] and contains_run?(words, pattern)

      _ ->
        false
    end)
  end

  defp command_matches?(_cmd, _list), do: false

  defp command_words(text), do: String.split(text, ~r/[\s;&|()<>`$"'\\\/{}]+/, trim: true)

  defp contains_run?(words, pattern) do
    words |> Enum.chunk_every(length(pattern), 1, :discard) |> Enum.member?(pattern)
  end

  def load_effective_settings(agent_cfg) do
    app_dir = Map.get(agent_cfg, "appDataDir", Discovery.default_app_data_dir())
    settings_path = Path.join(app_dir, "settings.json")

    file_settings =
      case File.read(settings_path) do
        {:ok, raw} ->
          case JSON.decode(raw) do
            {:ok, map} when is_map(map) -> map
            _ -> %{}
          end

        _ ->
          %{}
      end

    session_override = Map.get(agent_cfg, "settingsOverride", %{})
    app_policy = app_policy()

    settings =
      app_policy |> Map.merge(file_settings) |> Map.merge(session_override, &merge_setting/3)

    prefixes =
      if agent_cfg["commandRulesScope"] == "user", do: CommandRules.load(agent_cfg), else: []

    persisted = %{"permissions" => %{"commandPrefixes" => prefixes}}
    Map.merge(settings, persisted, &merge_setting/3)
  end

  # `permissions` lists add up across the layers, so a session entry never drops the file's entries.
  defp merge_setting("permissions", %{} = low, %{} = high) do
    Map.merge(low, high, fn
      _k, l, h when is_list(l) and is_list(h) -> Enum.uniq(l ++ h)
      _k, _l, h -> h
    end)
  end

  defp merge_setting(_key, _low, high), do: high

  defp app_policy do
    case SuperPi.Config.get(:permissions, []) do
      cfg when is_list(cfg) -> cfg |> Map.new(fn {k, v} -> {to_string(k), v} end)
      cfg when is_map(cfg) -> Map.new(cfg, fn {k, v} -> {to_string(k), v} end)
      _ -> %{}
    end
  end

  defp allowed_by_workspace_boundary?(tool_name, args, agent_cfg, settings) do
    allow_non_ws? = Map.get(settings, "allowNonWorkspaceAccess", false) == true

    cond do
      allow_non_ws? ->
        true

      tool_name in ["artifact_put", "artifact_get"] ->
        # These touch the workspace only through an optional path argument.
        key = if tool_name == "artifact_put", do: "path", else: "to_path"

        case Map.get(args, key) do
          path when is_binary(path) and path != "" ->
            path_in_workspace?(path, agent_cfg, settings)

          _ ->
            true
        end

      tool_name not in @path_tools ->
        true

      true ->
        boundary_check(tool_name, args, agent_cfg, settings)
    end
  end

  defp path_in_workspace?(path, agent_cfg, settings) do
    ws_paths =
      if Map.has_key?(agent_cfg, "workspacePaths"),
        do: SuperPi.WorkspacePaths.access_roots(agent_cfg),
        else: [File.cwd!() | agent_cfg["approvedWorkspacePaths"] || []]

    trusted = Map.get(settings, "trustedWorkspaces", [])

    real_target =
      path
      |> SuperPi.WorkspacePaths.absolute(SuperPi.WorkspacePaths.primary(agent_cfg))
      |> real_path()

    Enum.any?(Enum.map(ws_paths ++ trusted, &real_path/1), fn root ->
      root == "/" or real_target == root or String.starts_with?(real_target, root <> "/")
    end)
  end

  defp boundary_check(tool_name, args, agent_cfg, settings) do
    raw_path =
      Map.get(args, "path") || Map.get(args, "file_path") ||
        Map.get(args, "dir") || Map.get(args, "directory") ||
        Map.get(args, :path) || Map.get(args, :file_path) ||
        Map.get(args, :dir) || Map.get(args, :directory)

    raw_path =
      if (not is_binary(raw_path) or raw_path == "") and tool_name in @list_tools,
        do: ".",
        else: raw_path

    if not is_binary(raw_path) or raw_path == "" do
      false
    else
      path =
        if tool_name in @list_tools,
          do: raw_path,
          else:
            SuperPi.WorkspacePaths.file(raw_path, args, SuperPi.WorkspacePaths.primary(agent_cfg))

      path_in_workspace?(path, agent_cfg, settings)
    end
  end

  @doc "Resolves symlinks and parent components in filesystem order."
  def canonical_path(path), do: real_path(path)

  # Resolves a path the way the operating system does: one component at a time, following each
  # symlink before a later `..` is applied. Collapsing `..` first (as `Path.expand/1` does) would
  # treat `<workspace>/link/..` as `<workspace>` when `link` leads outside the workspace.
  @doc """
  True when `path` is `root` or inside it, after following symlinks component by component.
  Both must be absolute. A link inside `root` that points outside it is not inside.
  """
  @spec within?(String.t(), String.t()) :: boolean()
  def within?(path, root) when is_binary(path) and is_binary(root) do
    real_target = real_path(path)
    real_root = real_path(root)

    real_target != "" and real_root != "" and
      (real_root == "/" or real_target == real_root or
         String.starts_with?(real_target, real_root <> "/"))
  end

  defp real_path(path) when is_binary(path) do
    path = if String.starts_with?(path, "~"), do: Path.expand(path), else: path
    absolute = if Path.type(path) == :absolute, do: path, else: Path.join(File.cwd!(), path)
    walk(Path.split(absolute), [], @max_symlink_hops)
  end

  defp real_path(_), do: ""

  # `resolved` holds the resolved components in reverse order. `hops` bounds symlink loops.
  defp walk([], resolved, _hops), do: join_resolved(resolved)
  defp walk(["/" | rest], _resolved, hops), do: walk(rest, ["/"], hops)
  defp walk(["." | rest], resolved, hops), do: walk(rest, resolved, hops)
  defp walk([".." | rest], ["/"] = resolved, hops), do: walk(rest, resolved, hops)
  defp walk([".." | rest], [_ | up], hops), do: walk(rest, up, hops)
  defp walk([".." | rest], [], hops), do: walk(rest, [], hops)

  defp walk([name | rest], resolved, hops) do
    candidate = join_resolved([name | resolved])

    case File.read_link(candidate) do
      {:ok, _target} when hops <= 0 ->
        # Fail closed on symlink loop exhaustion so `within?/2` never treats an unresolved
        # loop inside the workspace as safe.
        ""

      {:ok, target} ->
        # An absolute target starts with "/", which resets `resolved`. A relative one continues
        # from the directory that holds the link.
        walk(Path.split(target) ++ rest, resolved, hops - 1)

      _ ->
        walk(rest, [name | resolved], hops)
    end
  end

  defp join_resolved(resolved), do: resolved |> Enum.reverse() |> Path.join()
end
