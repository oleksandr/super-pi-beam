defmodule SuperPi.BuiltinTools do
  @moduledoc """
  Names and effects of the built-in tools and of the aliases that a model may call.

  A leaf module with no dependencies: `SuperPi.PluginTools` reads it, and a dependency on
  `SuperPi.Tools` would close a compile cycle through the plugins.
  """

  @effects %{
    "read" => ["read"],
    "read_file" => ["read"],
    "grep" => ["read"],
    "search_files" => ["read"],
    "find" => ["read"],
    "find_files" => ["read"],
    "ls" => ["read"],
    "list_dir" => ["read"],
    "list_directory" => ["read"],
    "tool_search" => ["read"],
    "artifact_put" => ["state_write"],
    "artifact_get" => ["read"],
    "artifact_list" => ["read"],
    "write" => ["fs_write"],
    "write_file" => ["fs_write"],
    "edit" => ["fs_write"],
    "edit_file" => ["fs_write"],
    "bash" => ["exec"],
    "sh" => ["exec"],
    "terminal" => ["exec"],
    "run_command" => ["exec"],
    "exec" => ["exec"]
  }

  @doc "The effects of a built-in tool or alias, or `nil`."
  @spec effects(String.t()) :: [String.t()] | nil
  def effects(name), do: Map.get(@effects, name)

  @doc "True for a built-in tool or alias a plugin must not redeclare."
  @spec builtin?(String.t()) :: boolean()
  def builtin?(name), do: Map.has_key?(@effects, name)
end
