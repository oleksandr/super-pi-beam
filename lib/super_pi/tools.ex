defmodule SuperPi.Tools do
  @moduledoc """
  Built-in 3-Channel Tool Suite, 5 `ToolExposure` Modes, and Deferred `tool_search` Registry (`Step 8`).

  ## 3-Channel Tool Results (`Decision 06`)
  Every tool execution returns a normalized map with:
  - `"output"` — Concise string sent to the LLM context (`pi.message` role `tool`).
  - `"structured_output"` — Typed JSON map for programmatic consumers and Codemode scripts.
  - `"details"` — Rich metadata (`diff`, `line_count`, `spilled_path`, `duration_ms`) for UI inspectors.
  - `"control"` (optional) — Control directives (`%{"add_tools" => [...]}`, `%{"handoff" => ...}`, `%{"terminate" => true}`).

  ## 5 `ToolExposure` Modes
  - `:direct` — Exposed in the active LLM tool declarations and callable from Codemode.
  - `:model_only` — Exposed in the LLM tool declarations only (e.g., `tool_search`).
  - `:codemode` — Callable inside Codemode scripts only; omitted from top-level LLM declarations to save tokens.
  - `:deferred` — Omitted from initial LLM declarations; discovered and activated dynamically via `tool_search`.
  - `:hidden` — Internal/disabled tool.
  """

  alias SuperPi.AI.ToolSchemas
  alias SuperPi.Artifacts.Tools, as: ArtifactTools
  alias SuperPi.BuiltinTools
  alias SuperPi.Durable.DeferredFlusher
  alias SuperPi.Durable.Doc
  alias SuperPi.Env.ClientFS
  alias SuperPi.Env.Workspace
  alias SuperPi.MCP.Manager, as: MCPManager
  alias SuperPi.PluginTools
  alias SuperPi.WorkspacePaths

  @catalog_ets :super_pi_tool_catalog
  @exposures [:direct, :model_only, :codemode, :deferred, :hidden]
  @effects ~w(read fs_write exec net_read net_write state_write)

  @tool_search_limit_default 10
  @tool_search_limit_max 1_000

  @edit_old_text_keys [
    :old_text,
    "old_text",
    :oldText,
    "oldText",
    :old_string,
    "old_string",
    :target,
    "target"
  ]

  @edit_new_text_keys [
    :new_text,
    "new_text",
    :newText,
    "newText",
    :new_string,
    "new_string",
    :replacement,
    "replacement"
  ]

  @type exposure :: :direct | :model_only | :codemode | :deferred | :hidden

  @doc "The effect vocabulary: `read`, `fs_write`, `exec`, `net_read`, `net_write`, `state_write`."
  @spec effect_vocabulary() :: [String.t()]
  def effect_vocabulary, do: @effects

  @doc """
  Effects of a tool: what a call changes or reaches.

  | Effect | Meaning |
  |---|---|
  | `read` | Reads the workspace or answers from existing state. Changes nothing. |
  | `fs_write` | Writes workspace files. |
  | `exec` | Runs a command. |
  | `net_read` | Reads from the network (a GET). |
  | `net_write` | Sends data out or changes a remote system. |
  | `state_write` | Changes Super-Pi state (artifacts, todos, memory, schedules), not the workspace. |

  A tool states its effects in an `"effects"` list on its spec. The lookup order is: the trusted
  plugin declaration, the spec in `agent_cfg["tools"]`, the catalog, then built-in tools.
  `nil` means the tool is unknown, which every policy treats as the most dangerous kind.
  """
  @spec effects(String.t(), map() | nil) :: [String.t()] | nil
  def effects(tool_name, agent_cfg \\ nil) when is_binary(tool_name) do
    from_plugin(tool_name, agent_cfg) ||
      from_agent_cfg(tool_name, agent_cfg) ||
      from_catalog(tool_name) ||
      BuiltinTools.effects(tool_name)
  end

  @doc """
  Ensures the public ETS catalog table exists and is seeded with built-in tools.
  """
  @spec ensure_catalog_ets!() :: :ets.table()
  def ensure_catalog_ets! do
    case :ets.whereis(@catalog_ets) do
      :undefined -> create_catalog_ets!()
      tid -> tid
    end
  end

  @doc """
  Registers a tool specification in the ETS catalog with one of the 5 `ToolExposure` modes.
  """
  @spec register_tool!(map(), exposure()) :: map()
  def register_tool!(%{"name" => name} = spec, exposure \\ :direct)
      when is_binary(name) and byte_size(name) > 0 and exposure in @exposures do
    ensure_catalog_ets!()
    entry = tool_entry(spec, exposure)
    :ets.insert(@catalog_ets, {name, entry})
    entry
  end

  @doc "The catalog form of a tool spec: one `\"parameters\"` key for the schema, whatever the source called it."
  @spec tool_entry(map(), exposure()) :: map()
  def tool_entry(%{"name" => name} = spec, exposure)
      when is_binary(name) and byte_size(name) > 0 and exposure in @exposures do
    spec
    |> Map.drop(["input_schema", "inputSchema"])
    |> Map.put("parameters", ToolSchemas.parameters(spec, name))
    |> Map.put("exposure", Atom.to_string(exposure))
  end

  @doc """
  Returns all tools that should be declared in the initial LLM request (`:direct` and `:model_only`).
  """
  @spec active_llm_tools() :: [map()]
  def active_llm_tools do
    ensure_catalog_ets!()

    @catalog_ets
    |> :ets.tab2list()
    |> Enum.map(&elem(&1, 1))
    |> Enum.filter(&(&1["exposure"] in ["direct", "model_only"]))
    |> Enum.sort_by(& &1["name"])
  end

  @doc """
  Searches `:deferred` (and `:direct`) tools by keyword query (`tool_search`) and returns matching
  tool schemas along with a `control: %{"add_tools" => matches}` directive that activates them
  in `pi.agent` (`Decision 06`).
  """
  @spec tool_search(term(), term()) :: map()
  def tool_search(query, max_results \\ @tool_search_limit_default)

  def tool_search(query, _max_results) when not is_binary(query) do
    error_result("tool_search", "Query must be a string")
  end

  def tool_search(_query, max_results) when not is_integer(max_results) or max_results < 0 do
    error_result("tool_search", "max_results must be a non-negative integer")
  end

  def tool_search(query, max_results) when is_binary(query) do
    ensure_catalog_ets!()
    query_down = query |> String.trim() |> String.downcase()
    limit = min(max_results, @tool_search_limit_max)

    if query_down == "" do
      empty_tool_search_result(query)
    else
      matches = search_catalog_tools(query_down, limit)
      names = Enum.map(matches, & &1["name"])

      %{
        "output" => "Activated #{length(matches)} matching tools: #{Enum.join(names, ", ")}",
        "structured_output" => %{"matches" => matches, "count" => length(matches)},
        "details" => %{"query" => query, "activated_names" => names},
        "control" => %{"add_tools" => matches}
      }
    end
  end

  @doc """
  Executes one of the 7 built-in tools (`read`, `write`, `edit`, `bash`, `grep`, `find`, `ls`) or `tool_search`.
  Supports common tool name aliases and argument variations with defensive parameter extraction.
  """
  @spec execute(term(), term(), map() | nil) :: map()
  def execute(tool_name, args, ctx \\ %{})

  def execute(tool_name, args, _ctx) when not is_binary(tool_name) or not is_map(args) do
    error_result(
      to_string(tool_name),
      "Invalid tool execution arguments: tool_name must be a string and args must be a map"
    )
  end

  def execute("mcp__" <> _ = tool_name, args, ctx) when is_map(args) do
    ensure_catalog_ets!()
    execute_mcp_tool(tool_name, args, ctx || %{})
  end

  def execute(tool_name, args, ctx) when is_binary(tool_name) and is_map(args) do
    ensure_catalog_ets!()
    execute_workspace_tool(tool_name, args, ctx || %{})
  end

  @doc """
  Builds the error result for a tool that is registered but has no implementation.

  A tool that cannot do its job must report an error. It must never report success.
  """
  @spec not_implemented_result(String.t()) :: map()
  def not_implemented_result(tool) when is_binary(tool) do
    %{
      "is_error" => true,
      "output" => "Tool #{tool} is not implemented",
      "structured_output" => %{"status" => "not_implemented", "error" => "not_implemented"},
      "details" => %{"error" => "not_implemented"}
    }
  end

  # -- Effect resolution helpers --

  defp from_plugin(tool_name, agent_cfg) do
    case PluginTools.declaration(tool_name, agent_cfg || %{}) do
      {_, spec} -> valid_effects(spec["effects"])
      nil -> nil
    end
  end

  defp from_agent_cfg(tool_name, agent_cfg) do
    with %{} <- agent_cfg,
         [_ | _] = tools <- Map.get(agent_cfg, "tools"),
         %{} = spec <- Enum.find(tools, &(is_map(&1) and &1["name"] == tool_name)) do
      valid_effects(spec["effects"])
    else
      _ -> nil
    end
  end

  defp from_catalog(tool_name) do
    ensure_catalog_ets!()

    case :ets.lookup(@catalog_ets, tool_name) do
      [{_, spec}] -> valid_effects(spec["effects"])
      _ -> nil
    end
  end

  defp valid_effects([_ | _] = list), do: if(Enum.all?(list, &(&1 in @effects)), do: list)
  defp valid_effects(_), do: nil

  # -- Catalog ETS initialization --

  defp create_catalog_ets! do
    heir = Process.whereis(DeferredFlusher)
    opts = catalog_ets_opts(heir)

    try do
      tid = :ets.new(@catalog_ets, opts)
      seed_builtin_tools!()
      maybe_give_away_catalog(tid, heir)
      tid
    rescue
      ArgumentError -> :ets.whereis(@catalog_ets)
    end
  end

  defp catalog_ets_opts(nil), do: [:named_table, :public, :set, read_concurrency: true]

  defp catalog_ets_opts(heir) when is_pid(heir) do
    [{:heir, heir, :catalog}, :named_table, :public, :set, read_concurrency: true]
  end

  defp maybe_give_away_catalog(tid, heir) when is_pid(heir) and heir != self() do
    :ets.give_away(tid, heir, :catalog)
  rescue
    _ -> :ok
  end

  defp maybe_give_away_catalog(_tid, _heir), do: :ok

  # -- Tool search helpers --

  defp empty_tool_search_result(query) do
    %{
      "output" => "No search query provided.",
      "structured_output" => %{"matches" => [], "count" => 0},
      "details" => %{"query" => query, "activated_names" => []},
      "control" => %{"add_tools" => []}
    }
  end

  defp search_catalog_tools(query_down, limit) do
    @catalog_ets
    |> :ets.tab2list()
    |> Enum.map(&elem(&1, 1))
    |> Enum.filter(&tool_matches_query?(&1, query_down))
    |> Enum.sort_by(& &1["name"])
    |> Enum.take(limit)
  end

  defp tool_matches_query?(tool, query_down) do
    searchable_exposure? = tool["exposure"] in ["deferred", "direct"]
    description = Map.get(tool, "description") || ""

    searchable_exposure? and
      (String.contains?(String.downcase(tool["name"]), query_down) or
         String.contains?(String.downcase(description), query_down))
  end

  # -- Execution routing & workspace helpers --

  defp execute_mcp_tool(tool_name, args, ctx) do
    with {:ok, ws} <- Workspace.resolve(ctx),
         true <- :net in ws.capabilities do
      MCPManager.call_tool(tool_name, args, conversation_scope(ctx))
    else
      false ->
        error_result(
          tool_name,
          "#{tool_name} needs network access, which this workspace does not allow"
        )

      {:error, message} ->
        error_result(tool_name, message)
    end
  end

  # The workspace (`SuperPi.Env.Workspace`) decides where file and command tools act, and
  # which tools exist at all. A tool is never run against another place than the one configured.
  defp execute_workspace_tool(tool_name, args, ctx) do
    case Workspace.resolve(ctx) do
      {:ok, ws} -> execute_in_workspace(tool_name, args, ws, ctx)
      {:error, message} -> error_result(tool_name, message)
    end
  end

  defp execute_in_workspace(tool_name, args, ws, ctx) do
    if Workspace.supports?(ws, tool_name, agent_cfg(ctx)) do
      dispatch_workspace_tool(tool_name, args, ws, ctx)
    else
      error_result(tool_name, "#{tool_name} is not available in a #{ws.kind} workspace")
    end
  end

  defp dispatch_workspace_tool(tool_name, args, ws, ctx) do
    result =
      case PluginTools.execute(tool_name, args, Map.put(ctx, :workspace, ws)) do
        :unhandled -> run(tool_name, args, ws, ctx)
        plugin_result -> plugin_result
      end

    add_notice(result, ws)
  catch
    {:workspace_error, message} -> error_result(tool_name, message)
  end

  defp conversation_scope(%{conversation_id: id}) when not is_nil(id), do: id
  defp conversation_scope(_ctx), do: :global

  defp agent_cfg(%{conversation_id: id}) when not is_nil(id),
    do: Doc.snapshot("conversation", id, "pi.agent")

  defp agent_cfg(_ctx), do: nil

  defp add_notice(%{"output" => out} = result, %{notice: notice})
       when is_binary(notice) and is_binary(out) do
    Map.put(result, "output", notice <> "\n" <> out)
  end

  defp add_notice(result, _ws), do: result

  defp default_dir(%{root: root}) when is_binary(root), do: root
  defp default_dir(_ws), do: File.cwd!()

  # A directory argument. In a confined workspace it must lie inside the root.
  defp ws_dir(%{confined?: true} = ws, value), do: Workspace.contain!(ws, value || ".")
  defp ws_dir(ws, value), do: WorkspacePaths.absolute(value || ".", default_dir(ws))

  defp ws_path(%{confined?: true} = ws, path, args),
    do: Workspace.contain!(ws, path, fetch_arg(args, [:cd, "cd", :dir, "dir", :cwd, "cwd"]))

  defp ws_path(ws, path, args), do: WorkspacePaths.file(path, args, default_dir(ws))

  # -- Built-in tool dispatch --

  defp run("artifact_" <> _ = tool_name, args, ws, ctx) do
    ArtifactTools.run(tool_name, args, ws, ctx)
  end

  defp run(tool_name, args, ws, ctx) do
    case Map.fetch(tool_handlers(), tool_name) do
      {:ok, handler} -> handler.(tool_name, args, ws, ctx)
      :error -> error_result(tool_name, :unknown_tool)
    end
  end

  defp tool_handlers do
    %{
      "read" => &run_read/4,
      "read_file" => &run_read/4,
      "write" => &run_write/4,
      "write_file" => &run_write/4,
      "edit" => &run_edit/4,
      "edit_file" => &run_edit/4,
      "bash" => &run_bash/4,
      "sh" => &run_bash/4,
      "terminal" => &run_bash/4,
      "run_command" => &run_bash/4,
      "exec" => &run_bash/4,
      "grep" => &run_grep/4,
      "search_files" => &run_grep/4,
      "find" => &run_find/4,
      "find_files" => &run_find/4,
      "ls" => &run_ls/4,
      "list_dir" => &run_ls/4,
      "list_directory" => &run_ls/4,
      "tool_search" => &run_tool_search/4
    }
  end

  defp run_read(name, args, ws, ctx) do
    case fetch_arg(args, [:path, "path", :file_path, "file_path"]) do
      nil ->
        error_result(name, "Missing required argument 'path'")

      path when not is_binary(path) ->
        error_result(name, "Argument 'path' must be a string")

      path ->
        read_resolved_file(name, ws_path(ws, path, args), args, ws, ctx)
    end
  end

  defp read_resolved_file(name, path, args, ws, ctx) do
    offset = fetch_arg(args, [:offset, "offset", :start_line, "start_line"], 1)
    limit = fetch_arg(args, [:limit, "limit", :end_line, "end_line"])

    case read_file_content(ctx, ws, path, offset, limit) do
      {:ok, content} ->
        line_count = length(String.split(content, "\n"))

        %{
          "output" => content,
          "structured_output" => %{"path" => path, "lines" => line_count},
          "details" => %{"path" => path, "line_count" => line_count}
        }

      {:error, reason} ->
        error_result(name, reason)
    end
  end

  # An ACP client may serve the read, to give the unsaved editor buffer (`Env.ClientFS`).
  defp read_file_content(ctx, ws, path, offset, limit) do
    case ClientFS.maybe_read(ctx, ws, path, line: offset, limit: limit) do
      :skip -> ws.env.read_file(path, offset: offset, limit: limit)
      result -> result
    end
  end

  defp run_write(name, args, ws, _ctx) do
    path = fetch_arg(args, [:path, "path", :file_path, "file_path"])
    content = fetch_arg(args, [:content, "content", :contents, "contents"])

    cond do
      is_nil(path) -> error_result(name, "Missing required argument 'path'")
      is_nil(content) -> error_result(name, "Missing required argument 'content'")
      true -> write_resolved_file(name, path, content, args, ws)
    end
  end

  defp write_resolved_file(name, path, content, args, ws) do
    resolved_path = ws_path(ws, path, args)

    case ws.env.write_file(resolved_path, content) do
      :ok ->
        bytes = byte_size(content)

        %{
          "output" => "Wrote #{bytes} bytes to #{path}",
          "structured_output" => %{"path" => path, "bytes" => bytes},
          "details" => %{"path" => path, "bytes_written" => bytes}
        }

      {:error, reason} ->
        error_result(name, reason)
    end
  end

  defp run_edit(name, args, ws, _ctx) do
    path = fetch_arg(args, [:path, "path", :file_path, "file_path"])
    old_text = fetch_arg(args, @edit_old_text_keys)
    new_text = fetch_arg(args, @edit_new_text_keys)

    cond do
      is_nil(path) -> error_result(name, "Missing required argument 'path'")
      is_nil(old_text) -> error_result(name, "Missing required argument 'old_text'")
      is_nil(new_text) -> error_result(name, "Missing required argument 'new_text'")
      true -> edit_resolved_file(name, path, old_text, new_text, args, ws)
    end
  end

  defp edit_resolved_file(name, path, old_text, new_text, args, ws) do
    resolved_path = ws_path(ws, path, args)

    case ws.env.edit_file(resolved_path, old_text, new_text) do
      {:ok, %{replacements: count}} ->
        %{
          "output" => "Replaced #{count} occurrence(s) in #{path}",
          "structured_output" => %{"path" => path, "replacements" => count},
          "details" => %{"path" => path, "replacements" => count}
        }

      {:error, reason} ->
        error_result(name, reason)
    end
  end

  defp run_bash(name, args, ws, _ctx) do
    command = fetch_arg(args, [:command, "command", :cmd, "cmd", :script, "script"])
    cd = ws_dir(ws, fetch_arg(args, [:cd, "cd", :dir, "dir", :cwd, "cwd"]))

    case command do
      nil -> error_result(name, "Missing required argument 'command'")
      cmd -> exec_shell_command(name, cmd, cd, ws.env)
    end
  end

  defp exec_shell_command(name, cmd, cd, env) do
    case env.exec_command("sh", ["-c", cmd], cd: cd) do
      {:ok, %{exit_code: code, output: out, spilled_path: spilled}} ->
        %{
          "is_error" => code != 0,
          "output" => out,
          "structured_output" => %{"exit_code" => code, "spilled_path" => spilled},
          "details" => %{"exit_code" => code, "spilled_path" => spilled, "command" => cmd}
        }

      {:error, reason} ->
        error_result(name, reason)
    end
  end

  defp run_grep(name, args, ws, _ctx) do
    root = ws_dir(ws, fetch_arg(args, [:path, "path", :dir, "dir"]))
    pattern = fetch_arg(args, [:pattern, "pattern", :query, "query"])

    case pattern do
      nil -> error_result(name, "Missing required argument 'pattern'")
      pat -> scan_lines_in_root(name, root, pat, ws.env)
    end
  end

  defp scan_lines_in_root(name, root, pat, env) do
    case env.scan_lines(root, pat) do
      {:ok, matches} ->
        formatted = Enum.map_join(matches, "\n", fn m -> "#{m.path}:#{m.line}:#{m.text}" end)
        count = length(matches)

        %{
          "output" => formatted,
          "structured_output" => %{"matches" => matches, "count" => count},
          "details" => %{"match_count" => count}
        }

      {:error, reason} ->
        error_result(name, reason)
    end
  end

  defp run_find(name, args, ws, _ctx) do
    root = ws_dir(ws, fetch_arg(args, [:path, "path", :dir, "dir"]))
    pattern = fetch_arg(args, [:pattern, "pattern", :glob, "glob"])

    case ws.env.list_files(root) do
      {:ok, files} ->
        filtered = filter_files_by_pattern(files, pattern)
        count = length(filtered)

        %{
          "output" => Enum.join(filtered, "\n"),
          "structured_output" => %{"files" => filtered, "count" => count},
          "details" => %{"file_count" => count}
        }

      {:error, reason} ->
        error_result(name, reason)
    end
  end

  defp run_ls(name, args, ws, _ctx) do
    dir = ws_dir(ws, fetch_arg(args, [:path, "path", :dir, "dir"]))

    case File.ls(Path.expand(dir)) do
      {:ok, entries} ->
        sorted = Enum.sort(entries)

        %{
          "output" => Enum.join(sorted, "\n"),
          "structured_output" => %{"entries" => sorted},
          "details" => %{"count" => length(sorted)}
        }

      {:error, reason} ->
        error_result(name, reason)
    end
  end

  defp run_tool_search(_name, args, _ws, _ctx) do
    query = fetch_arg(args, [:query, "query"], "")
    tool_search(query)
  end

  # -- Glob & argument helpers --

  defp filter_files_by_pattern(files, pattern)
       when is_binary(pattern) and byte_size(pattern) > 0 do
    tokens =
      ~r/(\*\*|\*|\?|[^\*\?]+)/
      |> Regex.scan(pattern)
      |> Enum.map_join(fn [_, token] -> glob_token_to_regex(token) end)

    case Regex.compile("(?:^|/)" <> tokens <> "$") do
      {:ok, regex} ->
        Enum.filter(files, fn file ->
          Regex.match?(regex, file) or Regex.match?(regex, Path.basename(file))
        end)

      {:error, _} ->
        files
    end
  end

  defp filter_files_by_pattern(files, _pattern), do: files

  defp glob_token_to_regex("**"), do: ".*"
  defp glob_token_to_regex("*"), do: "[^/]*"
  defp glob_token_to_regex("?"), do: "[^/]"
  defp glob_token_to_regex(other), do: Regex.escape(other)

  defp fetch_arg(args, keys, default \\ nil) when is_map(args) and is_list(keys) do
    Enum.find_value(keys, default, fn k ->
      Map.get(args, k) || Map.get(args, to_string(k))
    end)
  end

  defp error_result(tool, reason) do
    reason_str = inspect(reason)

    %{
      "is_error" => true,
      "output" => "Tool #{tool} failed: #{reason_str}",
      "structured_output" => %{"error" => reason_str},
      "details" => %{"error" => reason_str}
    }
  end

  defp seed_builtin_tools! do
    builtins = [
      {%{
         "name" => "read",
         "description" => "Read file contents with optional line offset and limit"
       }, :direct},
      {%{"name" => "write", "description" => "Write full contents to a file under FileLock"},
       :direct},
      {%{"name" => "edit", "description" => "Replace exact text in a file under FileLock"},
       :direct},
      {%{
         "name" => "bash",
         "description" => "Execute shell command safely with 4 MiB spill protection"
       }, :direct},
      {%{"name" => "grep", "description" => "Search files by regex pattern"}, :direct},
      {%{"name" => "find", "description" => "List non-ignored files in a directory tree"},
       :direct},
      {%{"name" => "ls", "description" => "List immediate directory entries"}, :direct},
      {%{
         "name" => "tool_search",
         "description" => "Search and activate deferred tools by keyword"
       }, :model_only}
    ]

    Enum.each(builtins, fn {spec, exp} ->
      :ets.insert(@catalog_ets, {spec["name"], Map.put(spec, "exposure", Atom.to_string(exp))})
    end)
  end
end
