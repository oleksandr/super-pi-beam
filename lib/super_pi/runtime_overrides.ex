defmodule SuperPi.RuntimeOverrides do
  @moduledoc """
  Test seams that every entry point (gateway, RPC, ACP, MCP, CLI, scheduler, subagents) honours.

  Interfaces start machines through `SuperPi.Conversation.Locator`, so they cannot take
  `Machine.start_link/1` options. Tests put the fakes in one map instead:

      config :super_pi, :runtime_overrides, %{llm_responder: fun, tool_executor: fun}

  | Key | Effect |
  |---|---|
  | `:llm_responder` | `fn payload, ctx -> {:ok, message} \\| {:error, reason} end` for every new machine. |
  | `:tool_executor` | `fn name, args, ctx -> result_map end` for every new machine. |
  | `:command_runner` | Module that implements `SuperPi.CommandRunner`. Wins over `config :super_pi, :command_runner`. |

  A machine started with an explicit option (`Machine.start_link(llm_responder: f)`, or the
  `:runtime_overrides` option of `Locator.ensure_started!/3`) keeps it. The map is read when a
  machine starts, so a running machine keeps the fakes it started with.

  ## Production guard

  Only test config may set the map: `config/test.exs` sets `config :super_pi,
  :allow_runtime_overrides, true`. Any other environment that sets a non-empty map raises, at
  application start and on every read. Unknown keys raise too.
  """

  @keys [:llm_responder, :tool_executor, :command_runner]
  @machine_keys [:llm_responder, :tool_executor]

  @type t :: %{
          optional(:llm_responder) => (term(), term() -> term()),
          optional(:tool_executor) => (term(), term(), term() -> term()),
          optional(:command_runner) => module()
        }

  @doc "The configured overrides as a map. Raises when they are set outside test config."
  @spec get() :: t()
  def get do
    :super_pi |> Application.get_env(:runtime_overrides, %{}) |> validate!()
  end

  @doc """
  Normalises `overrides` (map or keyword) to a map and checks it. Raises `ArgumentError` for an
  unknown key, or for a non-empty map when `:allow_runtime_overrides` is not `true`.
  """
  @spec validate!(map() | keyword() | nil) :: t()
  def validate!(nil), do: %{}

  def validate!(overrides) when is_list(overrides), do: overrides |> Map.new() |> validate!()

  def validate!(overrides) when is_map(overrides) do
    if overrides != %{} and
         Application.get_env(:super_pi, :allow_runtime_overrides, false) != true do
      raise ArgumentError,
            "runtime_overrides #{inspect(Map.keys(overrides))} are set, but only test config " <>
              "may set them (config :super_pi, :allow_runtime_overrides, true)"
    end

    case Map.keys(overrides) -- @keys do
      [] -> overrides
      unknown -> raise ArgumentError, "unknown runtime_overrides keys: #{inspect(unknown)}"
    end
  end

  @doc """
  Adds the machine fakes to `machine_opts`. Precedence: explicit `machine_opts`, then `per_call`,
  then the configured map.
  """
  @spec apply_to(keyword(), map() | keyword() | nil) :: keyword()
  def apply_to(machine_opts, per_call \\ nil) do
    get()
    |> Map.merge(validate!(per_call))
    |> Map.take(@machine_keys)
    |> Enum.reduce(machine_opts, fn {key, fun}, acc -> Keyword.put_new(acc, key, fun) end)
  end

  @doc "The command runner override, or `nil`."
  @spec command_runner() :: module() | nil
  def command_runner, do: Map.get(get(), :command_runner)
end
