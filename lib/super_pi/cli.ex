defmodule SuperPi.CLI do
  @moduledoc """
  Unified Command-Line Interface for Super-Pi-BEAM.

  Provides a single, standardized CLI for all agent harnesses:
  - Supports `--harness <id>` (`code`, `assistant`, `librarian`, `planner`). `--agent` is a deprecated alias:
    `self` selects `code`, `research` selects `planner`.
  - Supports non-interactive `-p` / `--prompt` / `--print` and streaming turns (`--input-format stream-json`).
  - Supports conversation continuation (`-c`, `--continue`) and resumption (`--conversation <id>`).
  - Unified subcommands for `harnesses`, `models`, `agents`, `mcp`, `plugins`, `remote-control`, and `session`.
  - Guarantees clean process lifecycle management with synchronous registry unregistration on shutdown.
  """

  alias SuperPi.Conversation.Machine
  alias SuperPi.Discovery
  alias SuperPi.Durable.{Doc, Storage}
  alias SuperPi.Harness
  alias SuperPi.Plugins.TranscriptLogger
  alias SuperPi.TUI.Owl, as: OwlTUI
  alias SuperPi.SessionModes

  # `--agent` values of earlier releases and the harness each one selects.
  @agent_aliases %{"self" => "super-pi-code", "research" => "super-pi-planner"}
  @chat_turn_timeout_ms 1_800_000
  @ask_attempts_max 20

  @switches [
    add_dir: :keep,
    agent: :string,
    continue: :boolean,
    conversation: :integer,
    dangerously_skip_permissions: :boolean,
    disable_slash_commands: :boolean,
    effort: :string,
    harness: :string,
    help: :boolean,
    input_format: :string,
    json: :boolean,
    json_schema: :string,
    log_file: :string,
    mode: :string,
    model: :string,
    new_project: :boolean,
    output_format: :string,
    print: :string,
    print_timeout: :integer,
    project: :string,
    prompt: :string,
    prompt_interactive: :string,
    remote_control: :boolean,
    sandbox: :boolean,
    settings: :string,
    strict: :boolean,
    workflow: :string
  ]

  @aliases [
    c: :continue,
    H: :harness,
    h: :help,
    i: :prompt_interactive,
    p: :print
  ]

  @alias_strings Map.new(@aliases, fn {short, key} -> {Atom.to_string(short), key} end)

  @slash_commands [
    %{"name" => "/plan", "description" => "Switch to read-only architectural planning mode"},
    %{
      "name" => "/workflow",
      "description" => "Select coding workflow (/workflow ask|plan|build)"
    },
    %{"name" => "/goal", "description" => "Run autonomous multi-step goal with verification"},
    %{"name" => "/boost", "description" => "Maximize reasoning effort (effort=max)"},
    %{"name" => "/compact", "description" => "Compact conversation context"},
    %{"name" => "/model", "description" => "Switch active LLM model (/model <name>)"},
    %{
      "name" => "/mode",
      "description" =>
        "Switch profile (/mode ask|plan|build|<id>); legacy permission modes also work"
    },
    %{"name" => "/fork", "description" => "Fork current conversation branch"},
    %{"name" => "/help", "description" => "Display keyboard shortcuts and slash commands"}
  ]

  @doc """
  The slash commands that every interface lists: RPC `workspace.metadata` and ACP
  `available_commands_update`. Each is `%{"name", "description"}`.
  """
  def slash_commands, do: @slash_commands

  def default_extensions do
    Harness.Code.extensions()
  end

  def models_catalog do
    SuperPi.AI.Providers.catalog()
  end

  @doc """
  Harnesses as the `agents` entries of `workspace.metadata`. The key is kept for wire compatibility.
  Each entry has `"id"` and `"description"` plus the harness capabilities.
  """
  def agents_catalog do
    Enum.map(Harness.list(), fn mod ->
      mod |> Harness.capabilities() |> Map.put("description", mod.description())
    end)
  end

  @doc """
  Parses command-line arguments (`argv`) into `{:subcommand, cmd, args, flags}` or `{:run, flags, positional}`.
  """
  def parse_args(argv) when is_list(argv) do
    {flag_tokens, positional} = split_flags(argv)

    {parsed, _rest, _invalid} =
      OptionParser.parse(flag_tokens,
        strict: @switches,
        aliases: @aliases
      )

    flags = normalize_flags(parsed)

    if subcommand?(positional) do
      [sub | rest] = positional
      {:subcommand, sub, rest, flags}
    else
      {:run, flags, positional}
    end
  end

  defp split_flags(argv), do: split_flags(argv, [], [])

  defp split_flags([], flags, pos), do: {Enum.reverse(flags), Enum.reverse(pos)}

  defp split_flags(["--" | rest], flags, pos),
    do: {Enum.reverse(flags), Enum.reverse(pos) ++ rest}

  defp split_flags(["--" <> long = tok | rest], flags, pos) do
    {name, has_inline?} =
      case String.split(long, "=", parts: 2) do
        [n, _] -> {n, true}
        [n] -> {n, false}
      end

    key = name |> String.replace("-", "_") |> existing_switch()

    cond do
      is_nil(key) -> split_flags(rest, flags, [tok | pos])
      has_inline? -> split_flags(rest, [tok | flags], pos)
      @switches[key] in [:boolean] -> split_flags(rest, [tok | flags], pos)
      true -> take_value(tok, rest, flags, pos)
    end
  end

  defp split_flags(["-" <> short = tok | rest], flags, pos) when byte_size(short) == 1 do
    case Map.get(@alias_strings, short) do
      nil ->
        split_flags(rest, flags, [tok | pos])

      key ->
        if @switches[key] == :boolean,
          do: split_flags(rest, [tok | flags], pos),
          else: take_value(tok, rest, flags, pos)
    end
  end

  defp split_flags([tok | rest], flags, pos), do: split_flags(rest, flags, [tok | pos])

  defp take_value(tok, [value | rest], flags, pos),
    do: split_flags(rest, [value, tok | flags], pos)

  defp take_value(tok, [], flags, pos), do: split_flags([], [tok | flags], pos)

  defp existing_switch(name) do
    Enum.find_value(Keyword.keys(@switches), fn k -> if Atom.to_string(k) == name, do: k end)
  end

  @top_subcommands [
    "agent",
    "agents",
    "models",
    "harness",
    "harnesses",
    "changelog",
    "help",
    "chat"
  ]
  @mcp_actions ["list", "add", "remove", "enable", "disable"]
  @plugin_actions ["list", "enable", "disable", "validate"]
  @remote_actions ["start", "status", "stop"]

  defp subcommand?([sub]) when sub in @top_subcommands, do: true
  defp subcommand?(["run" | _]), do: true

  defp subcommand?(["help", sub])
       when sub in @top_subcommands or sub in ["mcp", "plugin", "plugins"], do: true

  defp subcommand?([sub]) when sub in ["mcp", "plugin", "plugins", "remote-control"], do: true
  defp subcommand?(["mcp", action | _]), do: action in @mcp_actions

  defp subcommand?([sub, action | _]) when sub in ["plugin", "plugins"],
    do: action in @plugin_actions

  defp subcommand?(["remote-control", action | _]), do: action in @remote_actions
  defp subcommand?(_), do: false

  @doc """
  Executes the parsed CLI command and returns `{exit_code, output_string}`.
  """
  def run(argv, opts \\ []) when is_list(argv) do
    case parse_args(argv) do
      {:subcommand, sub, rest, flags} ->
        dispatch_subcommand(sub, rest, flags, opts)

      {:run, %{help: true}, _pos} ->
        {0, help_text()}

      {:run, flags, positional} ->
        execute_session(flags, positional, opts)
    end
  end

  defp dispatch_subcommand("help", _rest, _flags, _opts), do: {0, help_text()}

  defp dispatch_subcommand(sub, rest, flags, opts) when sub in ["agent", "agents"] do
    # Deprecated: agent profiles are harnesses now.
    run(["harnesses" | rest], Keyword.put(opts, :flags, flags))
  end

  defp dispatch_subcommand("models", _rest, _flags, _opts), do: {0, format_models_catalog()}

  defp dispatch_subcommand(sub, _rest, _flags, _opts) when sub in ["harness", "harnesses"],
    do: {0, format_harnesses_table()}

  defp dispatch_subcommand("mcp", rest, _flags, opts), do: run_mcp_subcommand(rest, opts)

  defp dispatch_subcommand(sub, rest, flags, opts) when sub in ["plugin", "plugins"],
    do: run_plugin_subcommand(rest, flags, opts)

  defp dispatch_subcommand("remote-control", rest, _flags, _opts),
    do: run_remote_control_subcommand(rest)

  defp dispatch_subcommand("run", rest, flags, opts) do
    case Enum.join(rest, " ") do
      "" -> execute_session(%{flags | print: read_stdin_prompt(opts)}, [], opts)
      prompt -> execute_session(%{flags | print: prompt}, [], opts)
    end
  end

  defp dispatch_subcommand("chat", _rest, flags, opts),
    do: execute_session(flags, [], Keyword.put(opts, :chat, true))

  defp dispatch_subcommand("changelog", _rest, _flags, _opts),
    do: {0, "Super-Pi-BEAM v0.3.0 (OTP 28 / Elixir 1.20)"}

  defp format_models_catalog do
    SuperPi.AI.Providers.catalog()
    |> Enum.map(fn m ->
      note = if m["available"], do: "", else: "  [#{m["provider"]}: not configured]"
      String.pad_trailing(m["id"], 26) <> m["label"] <> note
    end)
    |> Enum.join("\n")
  end

  defp format_harnesses_table do
    harnesses = Harness.list()
    id_w = max_col_width(harnesses, & &1.id(), 10)
    name_w = max_col_width(harnesses, & &1.name(), 4)

    header =
      String.pad_trailing("HARNESS ID", id_w) <>
        String.pad_trailing("NAME", name_w) <> "DESCRIPTION"

    sep = String.duplicate("-", String.length(header) + 20)

    rows =
      Enum.map(harnesses, fn mod ->
        String.pad_trailing(mod.id(), id_w) <>
          String.pad_trailing(mod.name(), name_w) <> mod.description()
      end)

    Enum.join([header, sep | rows], "\n")
  end

  defp max_col_width(items, fun, floor_w) do
    items
    |> Enum.map(&(&1 |> fun.() |> String.length()))
    |> Enum.max(fn -> 0 end)
    |> max(floor_w)
    |> Kernel.+(2)
  end

  # --- Session Execution ---

  def execute_session(flags, positional, opts \\ []) do
    workspace_dirs = [File.cwd!() | flags.add_dirs] |> Enum.map(&Path.expand/1) |> Enum.uniq()
    global_dir = Keyword.get(opts, :global_config_dir, Discovery.default_global_config_dir())
    app_dir = Keyword.get(opts, :app_data_dir, Discovery.default_app_data_dir())

    case resolve_harness(flags, opts) do
      {:ok, harness_mod} ->
        start_session(flags, positional, opts, harness_mod, workspace_dirs, global_dir, app_dir)

      {:error, message} ->
        {1, message}
    end
  end

  defp resolve_harness(flags, opts) do
    case flags.harness || Keyword.get(opts, :harness) || Map.get(@agent_aliases, flags.agent) do
      nil ->
        {:ok, Harness.default()}

      name ->
        case Harness.fetch(name) do
          {:ok, mod} ->
            {:ok, mod}

          {:error, _} ->
            {:error, "Unknown harness: #{name}. Run `super-pi harnesses` to list them."}
        end
    end
  end

  defp start_session(flags, positional, opts, harness_mod, workspace_dirs, global_dir, app_dir) do
    resume =
      cond do
        is_integer(flags.conversation) -> %{id: flags.conversation}
        flags.continue -> Storage.latest_conversation()
        true -> nil
      end

    base_agent_defaults =
      harness_mod.agent_defaults(
        Enum.reject(
          [
            model: flags.model,
            effort: flags.effort,
            mode: flags.mode,
            workspace_paths: workspace_dirs
          ],
          fn {_k, v} -> is_nil(v) end
        )
      )

    agent_cfg =
      base_agent_defaults
      |> Map.merge(%{
        "harness" => harness_mod.id(),
        "commandRulesScope" => "user",
        "workspaceApprovalScope" => "conversation",
        "dangerouslySkipPermissions" => flags.dangerously_skip_permissions,
        "disableSlashCommands" => flags.disable_slash_commands,
        "workspacePaths" => workspace_dirs,
        "globalConfigDir" => global_dir,
        "appDataDir" => app_dir,
        "settingsOverride" => parse_settings_flag(flags.settings),
        "jsonSchema" => parse_json_schema_flag(flags.json_schema)
      })
      |> maybe_override("model", flags.model)
      |> maybe_override("effort", flags.effort)
      |> maybe_override("executionMode", flags.mode)
      # `--mode` never lifts a harness above its ceiling (`maxExecutionMode`).
      |> SuperPi.Plugins.Permissions.clamp_mode()

    case configure_workflow(flags, agent_cfg, resume) do
      {:ok, agent_cfg} ->
        start_configured_session(
          flags,
          positional,
          opts,
          harness_mod,
          workspace_dirs,
          app_dir,
          resume,
          agent_cfg
        )

      {:error, message} ->
        {1, message}
    end
  end

  defp configure_workflow(flags, agent, resume) do
    previous =
      if resume, do: Doc.snapshot("conversation", resume.id, "pi.agent") || %{}, else: %{}

    agent =
      case previous["approvedWorkspacePaths"] do
        [_ | _] = approved -> Map.put(agent, "approvedWorkspacePaths", approved)
        _ -> agent
      end

    agent =
      if resume && is_nil(flags.settings),
        do: Map.put(agent, "settingsOverride", previous["settingsOverride"] || %{}),
        else: agent

    cond do
      flags.workflow && not SessionModes.custom?(agent) ->
        {:error, "This harness does not supply custom session modes."}

      flags.workflow && flags.dangerously_skip_permissions ->
        {:error, "Permission flags conflict with the selected mode."}

      flags.workflow ->
        with {:ok, updated} <- SessionModes.select(agent, flags.workflow, operator: true) do
          if flags.mode && flags.mode != updated["executionMode"],
            do: {:error, "Permission flags conflict with the selected mode."},
            else: {:ok, updated}
        end

      SessionModes.custom?(agent) and flags.dangerously_skip_permissions ->
        SessionModes.select(agent, "auto", operator: true)

      flags.mode && SessionModes.custom?(agent) ->
        SessionModes.select(agent, flags.mode, operator: true)

      flags.mode ->
        {:ok, agent}

      resume ->
        {:ok, SessionModes.restore(agent, previous)}

      true ->
        {:ok, agent}
    end
  end

  defp start_configured_session(
         flags,
         positional,
         opts,
         harness_mod,
         workspace_dirs,
         app_dir,
         resume,
         agent_cfg
       ) do
    conv =
      if resume do
        Storage.configure_agent!(resume.id, agent_cfg)
        resume
      else
        Storage.create_conversation!(agent: agent_cfg)
      end

    active_extensions = Keyword.get(opts, :extensions, harness_mod.extensions())

    machine_opts =
      [
        conversation_id: conv.id,
        extensions: active_extensions
      ]
      |> maybe_put(:llm_responder, Keyword.get(opts, :llm_responder))
      |> maybe_put(:tool_executor, Keyword.get(opts, :tool_executor))
      |> SuperPi.RuntimeOverrides.apply_to()

    {:ok, pid, started?} = start_or_attach_machine(conv.id, machine_opts)

    try do
      run_session(conv, pid, flags, positional, workspace_dirs, app_dir, opts)
    after
      if started? and Process.alive?(pid), do: stop_machine(conv.id, pid)
    end
  end

  defp stop_machine(conv_id, pid) do
    GenServer.stop(pid, :normal, 5_000)
    SuperPi.Conversation.Locator.await_gone(conv_id, 250)
    :ok
  end

  defp run_session(conv, pid, flags, positional, workspace_dirs, app_dir, opts) do
    prompt_text = flags.print || flags.prompt || Enum.join(positional, " ")

    result =
      cond do
        flags.input_format == "stream-json" ->
          run_stream_json_turns(conv.id, pid, opts, app_dir)

        Keyword.get(opts, :interactive_tui, false) and
            (prompt_text == "" or flags.prompt_interactive != nil) ->
          launch_interactive_tui(conv.id, flags, workspace_dirs, opts)

        prompt_text != "" or flags.prompt_interactive != nil ->
          effective_prompt = if prompt_text != "", do: prompt_text, else: flags.prompt_interactive

          case Machine.submit(pid, effective_prompt) do
            {:ok, :handled_by_extension} ->
              TranscriptLogger.sync_transcript!(conv.id, app_data_dir: app_dir)
              {0, format_output(%{"status" => "handled"}, flags.output_format)}

            {:ok, assistant_msg} ->
              TranscriptLogger.sync_transcript!(conv.id, app_data_dir: app_dir)
              {0, format_output(assistant_msg, flags.output_format)}

            {:error, reason} ->
              {1, format_output(%{"error" => format_reason(reason)}, flags.output_format)}
          end

        true ->
          chat_loop(conv.id, pid, flags, app_dir, opts)
      end

    result
  end

  # --- Interactive chat (line REPL) ---

  defp chat_loop(conv_id, pid, flags, app_dir, opts) do
    read = Keyword.get(opts, :read_line, &IO.gets/1)
    write = Keyword.get(opts, :write, &IO.write/1)
    Phoenix.PubSub.subscribe(SuperPi.PubSub, "conversation:#{conv_id}")
    # The terminal can answer `ask_question` calls from the model.
    SuperPi.UI.Broker.register_responder(conv_id)
    write.("Super-Pi conversation #{conv_id}. /exit to quit.\n")
    code = chat_turns(conv_id, pid, flags, app_dir, read, write)
    Phoenix.PubSub.unsubscribe(SuperPi.PubSub, "conversation:#{conv_id}")
    {code, ""}
  end

  defp chat_turns(conv_id, pid, flags, app_dir, read, write) do
    case read.("> ") do
      line when line in [:eof, nil] ->
        0

      {:error, _} ->
        1

      line ->
        case String.trim(line) do
          "" ->
            chat_turns(conv_id, pid, flags, app_dir, read, write)

          cmd when cmd in ["/exit", "/quit"] ->
            0

          text ->
            chat_turn(conv_id, pid, text, flags, app_dir, read, write)
            chat_turns(conv_id, pid, flags, app_dir, read, write)
        end
    end
  end

  # Runs one turn and prints text deltas as they arrive. Falls back to the final
  # message when the provider streamed nothing.
  defp chat_turn(conv_id, pid, text, flags, app_dir, read, write) do
    timeout_ms = chat_turn_timeout_ms()
    task = Task.async(fn -> Machine.submit(pid, text, timeout: timeout_ms) end)
    {result, streamed?} = await_turn(task, conv_id, read, write, false)

    case result do
      {:ok, :handled_by_extension} ->
        write.("[handled]\n")

      {:ok, msg} ->
        unless streamed?, do: write.(format_output(msg, "text"))
        write.("\n")

      {:error, reason} ->
        write.("\nerror: #{format_reason(reason)}\n")
    end

    TranscriptLogger.sync_transcript!(conv_id, app_data_dir: app_dir)
    flags
  end

  defp await_turn(%Task{ref: ref} = task, conv_id, read, write, streamed?) do
    receive do
      {:conversation_event, _id, %{} = wire} ->
        {items, _} = SuperPi.Event.Renderer.TUI.render(SuperPi.Event.from_wire(wire), nil)

        streamed? =
          Enum.reduce(items, streamed?, fn
            {:text, delta}, _ ->
              write.(delta)
              true

            {:ask, request}, acc ->
              answer_questionnaire(conv_id, request, read, write)
              acc

            {:permission, request}, acc ->
              answer_permission(request, read, write)
              acc

            _other, acc ->
              acc
          end)

        await_turn(task, conv_id, read, write, streamed?)

      {^ref, result} ->
        Process.demonitor(ref, [:flush])
        {result, streamed?}

      {:DOWN, ^ref, :process, _pid, reason} ->
        {{:error, reason}, streamed?}
    end
  end

  # Asks each question on the terminal. Type an option number (several, comma separated, for a
  # multi-select question) or free text. End of input cancels the question.
  defp answer_questionnaire(
         conv_id,
         %{"request_id" => request_id, "questions" => questions},
         read,
         write
       ) do
    answers =
      Enum.reduce_while(questions, [], fn q, acc ->
        case ask_one(q, read, write) do
          {:ok, selected} ->
            {:cont, [%{"question" => q["question"], "selected" => selected} | acc]}

          :eof ->
            {:halt, :eof}
        end
      end)

    case answers do
      :eof -> SuperPi.UI.Broker.cancel_pending(conv_id)
      list -> SuperPi.UI.Broker.respond(request_id, Enum.reverse(list))
    end
  end

  # Asks whether a blocked tool call may run. Anything but a clear yes rejects it once. End of input
  # answers with a reject, never an allow.
  defp answer_permission(%{"request_id" => request_id} = request, read, write) do
    write.("\n? Allow #{request["tool_name"]}? (#{request["reason"]})\n")
    write.("  #{inspect(request["arguments"])}\n")

    keys = %{
      "allow_once" => "o",
      "allow_always" => "a",
      "reject_once" => "r",
      "reject_always" => "n"
    }

    options = Map.get(request, "options", SuperPi.Event.permission_options())

    write.(
      "  " <> Enum.map_join(options, "  ", &"[#{keys[&1["option_id"]]}] #{&1["name"]}") <> "\n"
    )

    choice =
      case read.("permission> ") do
        line when is_binary(line) ->
          case line |> String.trim() |> String.downcase() do
            "o" -> "allow_once"
            "a" -> "allow_always"
            "n" -> "reject_always"
            _ -> "reject_once"
          end

        _ ->
          "reject_once"
      end

    SuperPi.UI.Broker.respond(request_id, choice)
  end

  defp chat_turn_timeout_ms do
    SuperPi.Config.get(:cli_chat_turn_timeout_ms, @chat_turn_timeout_ms)
  end

  defp ask_one(q, read, write, attempts_remaining \\ @ask_attempts_max)

  defp ask_one(_q, _read, _write, attempts_remaining) when attempts_remaining <= 0, do: :eof

  defp ask_one(q, read, write, attempts_remaining) do
    options = List.wrap(q["options"])
    multi? = q["is_multi_select"] == true

    write.("\n? #{q["question"]}\n")
    options |> Enum.with_index(1) |> Enum.each(fn {opt, i} -> write.("  #{i}) #{opt}\n") end)
    if multi?, do: write.("  (several numbers, separated by commas)\n")

    case read.("answer> ") do
      line when line in [:eof, nil] ->
        :eof

      {:error, _} ->
        :eof

      line ->
        case parse_choice(String.trim(line), options, multi?) do
          nil -> ask_one(q, read, write, attempts_remaining - 1)
          selected -> {:ok, selected}
        end
    end
  end

  defp parse_choice("", _options, _multi?), do: nil

  defp parse_choice(text, options, multi?) do
    picks =
      text
      |> String.split(",", trim: true)
      |> Enum.map(&String.trim/1)
      |> Enum.map(fn token ->
        case Integer.parse(token) do
          {n, ""} when n >= 1 and n <= length(options) -> Enum.at(options, n - 1)
          _ -> token
        end
      end)

    if multi?,
      do: picks,
      else:
        if(options != [] and match?({_, ""}, Integer.parse(text)),
          do: hd(picks),
          else: text
        )
  end

  defp read_stdin_prompt(opts) do
    case Keyword.fetch(opts, :stdin_lines) do
      {:ok, lines} -> lines |> Enum.join("\n") |> String.trim()
      :error -> :stdio |> IO.read(:eof) |> to_string() |> String.trim()
    end
  end

  def launch_interactive_tui(conv_id, flags, workspace_dirs, opts \\ []) do
    {:ok, rpc_pid} = SuperPi.RPC.Server.start_link(port: 0)
    port = SuperPi.RPC.Server.port(rpc_pid)
    tui_bin = Keyword.get(opts, :tui_binary) || System.find_executable("super-pi-tui")

    res =
      if is_binary(tui_bin) and File.exists?(tui_bin) do
        args =
          [
            "--rpc-addr",
            "127.0.0.1:#{port}",
            "--conversation",
            to_string(conv_id),
            "--model",
            flags.model || SuperPi.Harness.Defaults.default_model(),
            "--effort",
            flags.effort || "medium",
            "--mode",
            flags.mode || "accept-edits",
            "--workspace",
            List.first(workspace_dirs) || File.cwd!()
          ] ++
            if(flags.prompt_interactive, do: ["--prompt", flags.prompt_interactive], else: [])

        port_handle =
          Port.open({:spawn_executable, tui_bin}, [
            :nouse_stdio,
            :exit_status,
            args: args
          ])

        receive do
          {^port_handle, {:exit_status, code}} -> {code, ""}
        end
      else
        {0, OwlTUI.render_status_bar(conv_id)}
      end

    GenServer.stop(rpc_pid, :normal, 5_000)
    res
  end

  # --- Subcommands ---

  defp run_mcp_subcommand(["list" | _], opts) do
    servers = TranscriptLogger.mcp_list(opts)
    header = "NAME   TYPE   STATUS   COMMAND/URL"

    rows =
      Enum.map(servers, fn s ->
        "#{String.pad_trailing(s.name, 6)} #{String.pad_trailing(s.type, 6)} #{String.pad_trailing(s.status, 8)} #{s.target}"
      end)

    {0, Enum.join([header | rows], "\n")}
  end

  defp run_mcp_subcommand(["add", name, cmd_or_url | args], opts) do
    spec =
      if String.starts_with?(cmd_or_url, "http://") or String.starts_with?(cmd_or_url, "https://") do
        %{"url" => cmd_or_url}
      else
        %{"command" => cmd_or_url, "args" => args}
      end

    TranscriptLogger.mcp_add(name, spec, opts)
    {0, "Added MCP server #{name}"}
  end

  defp run_mcp_subcommand(["remove", name | _], opts) do
    case TranscriptLogger.mcp_remove(name, opts) do
      :ok -> {0, "Removed MCP server #{name}"}
      {:error, :not_found} -> {1, "MCP server not found: #{name}"}
    end
  end

  defp run_mcp_subcommand(["enable", name | _], opts) do
    case TranscriptLogger.mcp_set_enabled(name, true, opts) do
      :ok -> {0, "Enabled MCP server #{name}"}
      {:error, :not_found} -> {1, "MCP server not found: #{name}"}
    end
  end

  defp run_mcp_subcommand(["disable", name | _], opts) do
    case TranscriptLogger.mcp_set_enabled(name, false, opts) do
      :ok -> {0, "Disabled MCP server #{name}"}
      {:error, :not_found} -> {1, "MCP server not found: #{name}"}
    end
  end

  defp run_mcp_subcommand(_, _opts) do
    {0, "Usage: super-pi mcp <add|remove|list|enable|disable>"}
  end

  defp run_plugin_subcommand(["list" | _], flags, opts) do
    plugins = TranscriptLogger.plugin_list(opts)

    if flags.json do
      {0, JSON.encode!(plugins)}
    else
      out =
        plugins
        |> Enum.map(fn p -> "#{p.id} (#{if p.enabled, do: "enabled", else: "disabled"})" end)
        |> Enum.join("\n")

      {0, out}
    end
  end

  defp run_plugin_subcommand(["enable", name | _], _flags, opts) do
    case TranscriptLogger.plugin_set_enabled(name, true, opts) do
      :ok -> {0, "Enabled plugin #{name}"}
      {:error, :not_found} -> {1, "Plugin not found: #{name}"}
    end
  end

  defp run_plugin_subcommand(["disable", name | _], _flags, opts) do
    case TranscriptLogger.plugin_set_enabled(name, false, opts) do
      :ok -> {0, "Disabled plugin #{name}"}
      {:error, :not_found} -> {1, "Plugin not found: #{name}"}
    end
  end

  defp run_plugin_subcommand(["validate", path | _], _flags, _opts) do
    case TranscriptLogger.plugin_validate(path) do
      {:ok, info} -> {0, JSON.encode!(info)}
      {:error, info} -> {1, JSON.encode!(info)}
    end
  end

  defp run_plugin_subcommand(_, _flags, _opts) do
    {0, "Usage: super-pi plugin <list|enable|disable|validate>"}
  end

  defp run_remote_control_subcommand(["status" | _]) do
    case Process.whereis(SuperPi.RPC.Server) do
      nil ->
        {1, JSON.encode!(%{"daemon" => "super_pi_rpc", "status" => "stopped"})}

      pid ->
        {0,
         JSON.encode!(%{
           "daemon" => "super_pi_rpc",
           "status" => "ready",
           "port" => SuperPi.RPC.Server.port(pid)
         })}
    end
  end

  defp run_remote_control_subcommand(["start" | _]) do
    {:ok, pid} = SuperPi.RPC.Server.start_link(port: 0)
    port = SuperPi.RPC.Server.port(pid)
    {0, JSON.encode!(%{"daemon" => "super_pi_rpc", "status" => "started", "port" => port})}
  end

  defp run_remote_control_subcommand(_) do
    {0, "Usage: super-pi remote-control <start|status|stop>"}
  end

  # --- Helpers ---

  # With injected `:stdin_lines` the results are returned as one string. With real
  # stdin each turn result is printed as soon as it is ready, so a driver process
  # can read one JSON line per turn.
  defp run_stream_json_turns(conv_id, pid, opts, app_dir) do
    {lines, live?} =
      case Keyword.fetch(opts, :stdin_lines) do
        {:ok, lines} -> {lines, false}
        :error -> {IO.stream(:stdio, :line), true}
      end

    results =
      lines
      |> Stream.map(&String.trim/1)
      |> Stream.reject(&(&1 == ""))
      |> Enum.map(fn line ->
        {code, json} = stream_json_turn(conv_id, pid, line)
        if live?, do: IO.puts(json)
        {code, json}
      end)

    TranscriptLogger.sync_transcript!(conv_id, app_data_dir: app_dir)
    code = if Enum.any?(results, fn {c, _} -> c != 0 end), do: 1, else: 0
    {code, if(live?, do: "", else: results |> Enum.map(&elem(&1, 1)) |> Enum.join("\n"))}
  end

  defp stream_json_turn(conv_id, pid, line) do
    prompt =
      case JSON.decode(line) do
        {:ok, %{"prompt" => p}} -> p
        {:ok, %{"text" => t}} -> t
        _ -> line
      end

    if is_binary(prompt) do
      case Machine.submit(pid, prompt) do
        {:ok, msg} ->
          {0,
           JSON.encode!(%{
             "type" => "turn_result",
             "conversation_id" => conv_id,
             "message" => msg_json(msg)
           })}

        {:error, reason} ->
          {1,
           JSON.encode!(%{
             "type" => "turn_error",
             "conversation_id" => conv_id,
             "error" => format_reason(reason)
           })}
      end
    else
      {1,
       JSON.encode!(%{
         "type" => "turn_error",
         "conversation_id" => conv_id,
         "error" => "prompt must be a string"
       })}
    end
  end

  defp format_reason(reason), do: SuperPi.AI.Provider.format_error(reason)

  defp msg_json(msg) when is_atom(msg), do: Atom.to_string(msg)
  defp msg_json(msg), do: msg

  defp format_output(msg, "json") when is_map(msg), do: JSON.encode!(msg)

  defp format_output(msg, "stream-json") when is_map(msg) do
    JSON.encode!(%{"type" => "result", "data" => msg})
  end

  defp format_output(%{"content" => blocks}, _text_format) when is_list(blocks) do
    blocks
    |> Enum.map(fn
      %{"type" => "text", "text" => t} -> t
      other -> JSON.encode!(other)
    end)
    |> Enum.join("\n")
  end

  defp format_output(other, _), do: inspect(other)

  defp normalize_flags(parsed) do
    %{
      add_dirs: Keyword.get_values(parsed, :add_dir),
      agent: Keyword.get(parsed, :agent),
      continue: Keyword.get(parsed, :continue, false),
      conversation: Keyword.get(parsed, :conversation),
      dangerously_skip_permissions: Keyword.get(parsed, :dangerously_skip_permissions, false),
      disable_slash_commands: Keyword.get(parsed, :disable_slash_commands, false),
      effort: Keyword.get(parsed, :effort),
      harness: Keyword.get(parsed, :harness),
      help: Keyword.get(parsed, :help, false),
      input_format: Keyword.get(parsed, :input_format, "text"),
      json: Keyword.get(parsed, :json, false),
      json_schema: Keyword.get(parsed, :json_schema),
      mode: Keyword.get(parsed, :mode),
      model: Keyword.get(parsed, :model),
      output_format: Keyword.get(parsed, :output_format, "text"),
      print: Keyword.get(parsed, :print),
      prompt: Keyword.get(parsed, :prompt),
      prompt_interactive: Keyword.get(parsed, :prompt_interactive),
      sandbox: Keyword.get(parsed, :sandbox, false),
      settings: Keyword.get(parsed, :settings),
      workflow: Keyword.get(parsed, :workflow)
    }
  end

  defp parse_settings_flag(nil), do: %{}

  defp parse_settings_flag(str) when is_binary(str) do
    case JSON.decode(str) do
      {:ok, map} when is_map(map) ->
        map

      _ ->
        case File.read(Path.expand(str)) do
          {:ok, raw} ->
            case JSON.decode(raw) do
              {:ok, map} when is_map(map) -> map
              _ -> %{}
            end

          _ ->
            %{}
        end
    end
  end

  defp parse_json_schema_flag(nil), do: nil

  defp parse_json_schema_flag(str) when is_binary(str) do
    case JSON.decode(str) do
      {:ok, map} when is_map(map) ->
        map

      _ ->
        case File.read(Path.expand(str)) do
          {:ok, raw} ->
            case JSON.decode(raw) do
              {:ok, map} when is_map(map) -> map
              _ -> nil
            end

          _ ->
            nil
        end
    end
  end

  defp start_or_attach_machine(conv_id, opts) do
    case SuperPi.Conversation.Locator.whereis(conv_id) do
      pid when is_pid(pid) -> {:ok, pid, false}
      nil -> with {:ok, pid} <- Machine.start_link(opts), do: {:ok, pid, true}
    end
  end

  defp maybe_put(kw, _k, nil), do: kw
  defp maybe_put(kw, k, v), do: Keyword.put(kw, k, v)

  defp maybe_override(map, _key, nil), do: map
  defp maybe_override(map, key, val), do: Map.put(map, key, val)

  def help_text do
    """
    Usage: super-pi [command] [options] [prompt]

    Options:
      -H, --harness                   Agent harness (code, assistant, librarian, planner)
      -p, --print, --prompt           Run a single prompt non-interactively and print the response
      -i, --prompt-interactive        Run an initial prompt interactively
      -c, --continue                  Continue the most recent conversation
      --conversation <id>             Resume a previous conversation by numeric ID
      --model <model>                 Active LLM model
      --mode <mode>                   Execution mode (auto, accept-edits, plan)
      --workflow <id>                 Session mode ID
      --effort <level>                Reasoning effort (low, medium, high, xhigh, max)
      --agent <profile>               Deprecated alias of --harness (self is code, research is planner)
      --add-dir <path>                Add a directory to the workspace (repeatable)
      --input-format <format>         Input format (text, stream-json)
      --output-format <format>        Output format (text, json, stream-json)
      --dangerously-skip-permissions  Auto-approve tool permissions without confirmation
      --disable-slash-commands        Disable slash command preprocessing
      --sandbox                       Run in an isolated execution sandbox
      --settings <json|file>          Session settings overrides
      --json-schema <json|file>       Enforce structured JSON output schema
      -h, --help                      Show help

    Commands:
      harnesses                       List available agent harnesses
      models                          List available LLM models
      agents                          Deprecated alias of harnesses
      mcp <list|add|remove|enable|disable> Manage MCP server configurations
      plugins <list|enable|disable|validate> Manage workspace plugins
      remote-control <start|status|stop> Control RPC daemon
      run [prompt]                    Run one prompt (reads stdin when no prompt is given)
      chat                            Interactive chat (default when stdin is a terminal)
      gateway [port]                  Start upstream inference HTTP gateway
      session <list|show <id>>        Inspect durable conversation sessions
    """
  end
end
