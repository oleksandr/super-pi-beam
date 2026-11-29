defmodule SuperPi.PluginTools do
  @moduledoc """
  Trusted tool declarations from the extensions composed by a harness. Specs are data; handlers
  remain in their owning plugin. `toolProviders` is server-owned and stripped from remote input.
  Administrative status is read from the trusted declaration, never from client-supplied specs.
  """

  alias SuperPi.BuiltinTools

  def declare(extensions, agent) do
    previous_names = agent["pluginToolNames"] || []

    providers =
      for ext <- extensions,
          mod = module(ext),
          Code.ensure_loaded?(mod),
          function_exported?(mod, :tools, 1),
          mod.tools(agent) != [],
          do: Atom.to_string(mod)

    agent = Map.put(agent, "toolProviders", Enum.uniq(providers))
    specs = Enum.flat_map(modules(agent), & &1.tools(agent))
    names = Enum.map(specs, & &1["name"])

    if length(names) != length(Enum.uniq(names)),
      do: raise(ArgumentError, "Duplicate plugin tool declaration")

    validate!(agent, agent["tools"] || [], specs, previous_names)

    agent
    |> Map.put("pluginToolNames", names)
    |> Map.put(
      "tools",
      Enum.reject(agent["tools"] || [], &(&1["name"] in (names ++ previous_names))) ++ specs
    )
  end

  # A plugin tool must not shadow a loadout or built-in tool, and an administrative tool bypasses
  # the permission gate, so it may only change Super-Pi state.
  defp validate!(agent, loadout, specs, previous_names) do
    owned =
      Map.new(modules(agent), fn mod -> {mod, Enum.map(mod.tools(agent), & &1["name"])} end)

    for spec <- specs do
      name = spec["name"]
      owner = Enum.find_value(owned, fn {mod, names} -> name in names && inspect(mod) end)

      if BuiltinTools.builtin?(name) or
           Enum.any?(
             loadout,
             # An identical entry is a snapshot from before `pluginToolNames` existed.
             &(&1["name"] == name and name not in previous_names and &1 != spec)
           ) do
        raise ArgumentError,
              "Plugin #{owner} declares tool `#{name}`, which is already a core or loadout tool"
      end

      if spec["administrative"] == true and not state_write_only?(spec) do
        raise ArgumentError,
              "Plugin #{owner} declares administrative tool `#{name}`; " <>
                "administrative tools must declare only the `state_write` effect and no capabilities"
      end
    end
  end

  defp state_write_only?(spec) do
    spec["effects"] == ["state_write"] and spec["capabilities"] in [nil, []]
  end

  def declaration(name, agent) do
    Enum.find_value(modules(agent), fn mod ->
      case Enum.find(mod.tools(agent), &(&1["name"] == name)) do
        nil -> nil
        spec -> {mod, spec}
      end
    end)
  end

  def administrative?(name, agent) do
    case declaration(name, agent) do
      {_, spec} -> spec["administrative"] == true
      nil -> false
    end
  end

  def policy(name, args, agent) do
    case declaration(name, agent) do
      {mod, spec} ->
        with {:ok, policy} <- mod.tool_policy(name, args, agent),
             do: {:ok, Map.put(policy, :administrative, spec["administrative"] == true)}

      nil ->
        {:ok, %{}}
    end
  end

  @doc """
  Runs a plugin tool through its owner. `toolProviders` in the stored agent names the owner, so
  when `ctx` carries `:extensions` (the machine always sets it), the owner must also be in that
  list. A plugin that left the harness then cannot run its tools from a stale snapshot.
  """
  def execute(name, args, ctx) do
    case declaration(name, agent(ctx)) do
      {mod, _spec} ->
        if enabled?(mod, ctx),
          do: mod.execute_tool(name, args, ctx),
          else: %{
            "is_error" => true,
            "output" => "Tool #{name} is not enabled: its plugin is not in this harness.",
            "details" => %{}
          }

      nil ->
        :unhandled
    end
  end

  defp enabled?(mod, ctx) do
    case ctx[:extensions] do
      extensions when is_list(extensions) -> Enum.any?(extensions, &(module(&1) == mod))
      _ -> true
    end
  end

  def agent(ctx) do
    case ctx[:conversation_id] do
      id when is_integer(id) ->
        SuperPi.Durable.Doc.snapshot("conversation", id, "pi.agent") || %{}

      _ ->
        ctx[:agent] || %{}
    end
  end

  defp modules(agent) do
    for name <- agent["toolProviders"] || [],
        mod = existing_module(name),
        mod && Code.ensure_loaded?(mod) && function_exported?(mod, :tools, 1),
        do: mod
  end

  defp existing_module(name) do
    String.to_existing_atom(name)
  rescue
    ArgumentError -> nil
  end

  defp module({mod, _}), do: mod
  defp module(mod), do: mod
end
