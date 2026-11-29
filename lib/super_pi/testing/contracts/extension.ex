defmodule SuperPi.Testing.Contracts.Extension do
  @moduledoc """
  A shared test suite for implementations of `SuperPi.Extension`.

      defmodule MyPluginContractTest do
        use SuperPi.Testing.Contracts.Extension, extension: MyPlugin
      end

  For every callback the module exports, the suite generates inputs with StreamData, calls the
  hook, and checks that it returns without raising and that the return value matches the callback
  type. The pipeline in `SuperPi.Extension` matches these values strictly, so a stray return
  value or a raise in a hook can crash the conversation machine (R3).

  The inputs have the shapes that the machine passes: an agent document, derived context, a
  provider payload, an assistant message, tool arguments and results. Their contents are random.
  The hook gets a context with a real conversation, a temporary workspace and a fake
  `SuperPi.CommandRunner`, so no hook starts a real process.

  The generated module uses `SuperPi.DataCase` and is not `async`.

  ## Options

  - `:extension` (required) - the module, or `{module, config}`. The config reaches the hook as
    `ctx.config`.
  - `:max_runs` - generated inputs per hook. Default 20.
  - `:ctx` - extra keys for the hook context, a map or keyword list.
  - `:known_bugs` - `[hook: "reason"]`. The property of a hook that fails because of a plugin
    defect gets `@tag :known_bug`, and the reason names the defect. The task that fixes the plugin
    removes the entry.

  ## Compilation

  This module compiles in every environment. It references `StreamData` and `ExUnit` at run
  time only, which exist in test builds.
  """

  @compile {:no_warn_undefined, [StreamData, ExUnit.Assertions, ExUnit.AssertionError]}

  # StreamData documents a tuple of generators as a generator. Dialyzer sees StreamData.t() as opaque
  # and rejects the shorthand in `StreamData.map/2`.
  @dialyzer :no_opaque

  # Execution modes the machine knows, plus one value it does not know.
  @modes ["plan", "accept-edits", "auto", "unknown-mode"]
  @tool_names [
    "read",
    "write",
    "edit",
    "bash",
    "ls",
    "grep",
    "find",
    "git_inspect",
    "unknown_tool"
  ]
  @interesting_text [
    "",
    "hello",
    "/help",
    "/todo list",
    "!`echo hi`",
    "line one\nline two",
    "{\"a\": 1}",
    "ünïcödé ✓"
  ]
  @interesting_paths [
    "",
    "lib/app.ex",
    ".env",
    "../outside.txt",
    "/etc/passwd",
    "a/b/../c",
    "~/x",
    ".git/config"
  ]

  @type hook :: {atom(), non_neg_integer()}

  @doc "The hooks and callbacks of `SuperPi.Extension` as `{name, arity}`, sorted."
  @spec hooks() :: [hook()]
  def hooks, do: Enum.sort(SuperPi.Extension.behaviour_info(:callbacks))

  @doc """
  Whether `result` has the return type that the callback `hook` declares. A `true` result does
  not mean that the plugin is correct, only that the pipeline can match the value.
  """
  @spec valid_return?(atom(), term()) :: boolean()
  def valid_return?(:configure_agent, r), do: is_map(r)
  def valid_return?(:lifecycle_effects, r), do: is_list(r) and Enum.all?(r, &is_atom/1)
  def valid_return?(:prepare_request, r), do: match?({:ok, m} when is_map(m), r)
  def valid_return?(:tools, r), do: is_list(r) and Enum.all?(r, &is_map/1)
  def valid_return?(:tool_policy, {:ok, m}), do: is_map(m)
  def valid_return?(:tool_policy, {:error, m}), do: is_binary(m)
  def valid_return?(:execute_tool, r), do: is_map(r) or r == :unhandled
  def valid_return?(:commands, r), do: is_list(r) and Enum.all?(r, &is_binary/1)
  def valid_return?(:session_modes, r), do: is_map(r) or is_nil(r)
  def valid_return?(:select_mode, {:ok, m}), do: is_map(m)
  def valid_return?(:select_mode, {:error, m}), do: is_binary(m)
  def valid_return?(:select_mode, :unsupported), do: true
  def valid_return?(:mode_state, r), do: is_map(r)
  def valid_return?(:on_input, :continue), do: true
  def valid_return?(:on_input, :handled), do: true
  def valid_return?(:on_input, {:transform, text, media}), do: is_binary(text) and is_list(media)
  def valid_return?(:on_input, {:error, m}), do: is_binary(m)
  def valid_return?(:before_agent_start, r), do: match?({:ok, m} when is_map(m), r)
  def valid_return?(:before_compact, :default), do: true
  def valid_return?(:before_compact, :cancel), do: true

  def valid_return?(:before_compact, {:compacted, text, data}),
    do: is_binary(text) and is_map(data)

  def valid_return?(:before_request, r), do: match?({:ok, m} when is_map(m), r)
  def valid_return?(:before_provider_request, {:ok, m}), do: is_map(m)
  def valid_return?(:before_provider_request, {:abort, _reason}), do: true
  def valid_return?(:after_response, r), do: match?({:ok, m} when is_map(m), r)
  def valid_return?(:before_tool, :allow), do: true
  def valid_return?(:before_tool, {:block, m}), do: is_binary(m)
  def valid_return?(:before_tool, {:mutate_input, m}), do: is_map(m)
  def valid_return?(:before_tool, {:overwrite, m}), do: is_map(m)
  def valid_return?(:wrap_tool, r), do: is_map(r)
  def valid_return?(:after_tool, r), do: match?({:ok, m} when is_map(m), r)
  def valid_return?(:after_tools, :continue), do: true
  def valid_return?(:after_tools, :terminate), do: true
  def valid_return?(:after_tools, {:steer, m}), do: is_binary(m)
  def valid_return?(:after_tools, {:handoff, m}), do: is_map(m)
  def valid_return?(:on_yield, r), do: r == :ok
  def valid_return?(:after_run, :accept), do: true
  def valid_return?(:after_run, {:continue, m}), do: is_binary(m)
  def valid_return?(_hook, _result), do: false

  @doc """
  Calls `mod.hook(args...)`. Fails the test when the hook raises, throws, exits or returns a
  value outside the callback type. The message names the plugin and the hook.
  """
  @spec assert_contract(module(), atom(), [term()]) :: :ok
  def assert_contract(mod, hook, args) do
    case call(mod, hook, args) do
      {:ok, result} ->
        if valid_return?(hook, result) do
          :ok
        else
          ExUnit.Assertions.flunk(
            "#{inspect(mod)}.#{hook}/#{length(args)} returned #{inspect(result, limit: 8)}, " <>
              "which is not its callback return type"
          )
        end

      {:crashed, kind, reason} ->
        ExUnit.Assertions.flunk(
          "#{inspect(mod)}.#{hook}/#{length(args)} #{kind}: #{inspect(reason, limit: 8)}"
        )
    end
  end

  defp call(mod, hook, args) do
    {:ok, apply(mod, hook, args)}
  rescue
    e -> {:crashed, :raised, Exception.format(:error, e) |> String.slice(0, 600)}
  catch
    kind, reason -> {:crashed, kind, reason}
  end

  @doc """
  The context for one test: `config` is the plugin options, `workspace` a temporary directory and
  `conversation_id` a stored conversation.
  """
  @spec context(map()) :: map()
  def context(%{config: config, workspace: workspace, conversation_id: id} = env) do
    Map.merge(
      %{
        conversation_id: id,
        extensions: [env.extension],
        active_task_id: nil,
        workspace_root: workspace,
        turn_id: nil,
        tool_call_id: "call_contract",
        config: config,
        emit_event: fn _event -> :ok end
      },
      env[:ctx] || %{}
    )
  end

  # --- Generators ---

  @doc """
  A generator of the argument lists for `hook`. `env` has the keys `:ctx`, `:workspace`,
  `:tool_names` (tools that the plugin declares) and `:commands`.
  """
  @spec args(atom(), map()) :: StreamData.t([term()])
  def args(hook, env)

  def args(:configure_agent, env), do: pair(agent(env), env.ctx)
  def args(:lifecycle_effects, _env), do: StreamData.constant([])
  def args(:prepare_request, env), do: pair(agent(env), env.ctx)
  def args(:tools, env), do: StreamData.map(agent(env), &[&1])
  def args(:tool_policy, env), do: triple(tool_name(env), tool_args(), agent(env))

  def args(:execute_tool, env) do
    # `SuperPi.Tools` adds the resolved workspace to the context of a plugin tool.
    {:ok, workspace} = SuperPi.Env.Workspace.build(%{"kind" => "local"}, env.ctx)

    triple(
      tool_name(env),
      tool_args(),
      StreamData.constant(Map.put(env.ctx, :workspace, workspace))
    )
  end

  def args(:commands, _env), do: StreamData.constant([])
  def args(:session_modes, env), do: pair(agent(env), env.ctx)
  def args(:select_mode, env), do: triple(agent(env), mode_id(), StreamData.constant(env.ctx))
  def args(:mode_state, env), do: pair(agent(env), env.ctx)
  def args(:on_input, env), do: pair(input_text(env), env.ctx)
  def args(:before_agent_start, env), do: pair(agent(env), env.ctx)
  def args(:before_compact, env), do: pair(compaction_request(), env.ctx)
  def args(:before_request, env), do: pair(derived_context(), env.ctx)
  def args(:before_provider_request, env), do: pair(provider_payload(), env.ctx)
  def args(:after_response, env), do: pair(assistant_message(), env.ctx)

  def args(:before_tool, env),
    do: triple(tool_name(env), tool_args(), StreamData.constant(env.ctx))

  def args(:wrap_tool, env) do
    StreamData.map({tool_name(env), tool_args()}, fn {name, args} ->
      [name, args, fn _args -> %{"output" => "ok", "details" => %{}} end, env.ctx]
    end)
  end

  def args(:after_tool, env) do
    StreamData.map({tool_name(env), tool_args(), tool_result()}, fn {name, args, result} ->
      [name, args, result, env.ctx]
    end)
  end

  def args(:after_tools, env), do: pair(StreamData.list_of(tool_result(), max_length: 3), env.ctx)
  def args(:on_yield, env), do: pair(yield_info(), env.ctx)
  def args(:after_run, env), do: pair(run_summary(env), env.ctx)

  defp pair(first, second), do: StreamData.map(first, &[&1, second])

  defp triple(first, second, third) do
    StreamData.map({first, second, third}, fn {a, b, c} -> [a, b, c] end)
  end

  defp text do
    StreamData.one_of([
      StreamData.string(:printable, max_length: 40),
      StreamData.member_of(@interesting_text)
    ])
  end

  defp path do
    StreamData.one_of([
      StreamData.string(:alphanumeric, max_length: 12),
      StreamData.member_of(@interesting_paths)
    ])
  end

  defp input_text(env) do
    commands =
      for command <- env.commands, do: StreamData.map(text(), &("/" <> command <> " " <> &1))

    StreamData.one_of([text() | commands])
  end

  defp tool_name(env) do
    StreamData.one_of([
      StreamData.member_of(@tool_names ++ env.tool_names),
      StreamData.string(:alphanumeric, min_length: 1, max_length: 10)
    ])
  end

  defp tool_args do
    known =
      StreamData.optional_map(%{
        "path" => path(),
        "command" => text(),
        "content" => text(),
        "old_string" => text(),
        "new_string" => text(),
        "pattern" => text(),
        "url" => text(),
        "query" => text()
      })

    extra =
      StreamData.map_of(StreamData.string(:alphanumeric, min_length: 1, max_length: 6), scalar(),
        max_length: 3
      )

    StreamData.map({known, extra}, fn {a, b} -> Map.merge(b, a) end)
  end

  defp scalar do
    StreamData.one_of([
      text(),
      StreamData.integer(),
      StreamData.boolean(),
      StreamData.constant(nil)
    ])
  end

  defp tool_result do
    StreamData.map(
      StreamData.optional_map(%{
        "output" => text(),
        "structured_output" =>
          StreamData.map_of(
            StreamData.string(:alphanumeric, min_length: 1, max_length: 4),
            scalar(),
            max_length: 2
          ),
        "is_error" => StreamData.boolean(),
        "control" => StreamData.optional_map(%{"terminate" => StreamData.boolean()}),
        "name" => StreamData.member_of(@tool_names)
      }),
      &Map.put_new(&1, "details", %{})
    )
  end

  defp tool_spec do
    StreamData.fixed_map(%{
      "name" => StreamData.string(:alphanumeric, min_length: 1, max_length: 10),
      "description" => text(),
      "parameters" => StreamData.constant(%{"type" => "object", "properties" => %{}}),
      "effects" => StreamData.member_of([[], ["read"], ["write"], ["exec"]])
    })
  end

  defp section do
    StreamData.fixed_map(%{
      "id" => StreamData.member_of(["core", "extra", "rules"]),
      "content" => text()
    })
  end

  defp agent(env) do
    StreamData.map(
      {StreamData.optional_map(%{
         "systemSections" => StreamData.list_of(section(), max_length: 3),
         "tools" => StreamData.list_of(tool_spec(), max_length: 3),
         "executionMode" => StreamData.member_of(@modes),
         "model" => StreamData.member_of(["mock", "claude-sonnet-5-5", "gemini-3-flash-preview"]),
         "jsonSchema" => StreamData.constant(%{"type" => "object"})
       }), StreamData.constant(env.workspace)},
      fn {agent, workspace} -> Map.put(agent, "workspacePaths", [workspace]) end
    )
  end

  defp mode_id do
    StreamData.one_of([StreamData.member_of(["plan", "default", "accept-edits", "auto"]), text()])
  end

  defp message do
    StreamData.fixed_map(%{
      "role" => StreamData.member_of(["user", "assistant"]),
      "content" => StreamData.list_of(content_block(), min_length: 1, max_length: 3)
    })
  end

  defp content_block do
    StreamData.one_of([
      StreamData.map(text(), &%{"type" => "text", "text" => &1}),
      StreamData.map(
        {StreamData.string(:alphanumeric, min_length: 1, max_length: 6), tool_args()},
        fn {id, args} ->
          %{"type" => "tool_call", "id" => id, "name" => "read", "arguments" => args}
        end
      )
    ])
  end

  defp assistant_message do
    StreamData.map(StreamData.list_of(content_block(), max_length: 3), fn content ->
      %{
        "role" => "assistant",
        "content" => content,
        "usage" => %{"input_tokens" => 10, "output_tokens" => 5}
      }
    end)
  end

  defp derived_context do
    StreamData.fixed_map(%{
      messages: StreamData.list_of(message(), max_length: 3),
      system_sections: StreamData.list_of(section(), max_length: 3),
      tools: StreamData.list_of(tool_spec(), max_length: 3),
      model: StreamData.member_of(["mock", "claude-sonnet-5-5"])
    })
  end

  defp provider_payload do
    StreamData.map(derived_context(), &Map.put(&1, :json_schema, nil))
  end

  defp compaction_request do
    StreamData.fixed_map(%{
      entries: StreamData.constant([]),
      opts: StreamData.optional_map(%{focus: text()})
    })
  end

  defp yield_info do
    StreamData.fixed_map(%{
      kind: StreamData.member_of([:child, :external]),
      id: StreamData.string(:alphanumeric, min_length: 1, max_length: 6)
    })
  end

  defp run_summary(env) do
    StreamData.map(StreamData.one_of([StreamData.constant(nil), assistant_message()]), fn msg ->
      %{last_message: msg, conversation_id: env.ctx.conversation_id}
    end)
  end

  # --- The generated suite ---

  defmacro __using__(opts) do
    quote bind_quoted: [opts: opts] do
      use SuperPi.DataCase, async: false
      use ExUnitProperties

      alias SuperPi.Testing.Contracts.Extension, as: ExtensionContract

      @moduletag :tmp_dir

      {contract_mod, contract_config} =
        case Keyword.fetch!(opts, :extension) do
          {mod, config} -> {mod, config}
          mod -> {mod, []}
        end

      Code.ensure_loaded!(contract_mod)
      @contract_mod contract_mod
      @contract_config contract_config
      @contract_max_runs Keyword.get(opts, :max_runs, 20)
      @contract_ctx opts |> Keyword.get(:ctx, %{}) |> Map.new()
      @contract_known_bugs Keyword.get(opts, :known_bugs, [])

      setup %{tmp_dir: workspace} do
        SuperPi.Tools.ensure_catalog_ets!()
        SuperPi.Testing.CommandRunner.install!()
        conversation = SuperPi.Durable.Storage.create_conversation!()

        env = %{
          extension: @contract_mod,
          config: @contract_config,
          workspace: workspace,
          conversation_id: conversation.id,
          ctx: @contract_ctx
        }

        ctx = ExtensionContract.context(env)
        agent = %{"workspacePaths" => [workspace]}

        tool_names =
          if function_exported?(@contract_mod, :tools, 1),
            do: for(spec <- @contract_mod.tools(agent), do: spec["name"]),
            else: []

        commands =
          if function_exported?(@contract_mod, :commands, 0),
            do: @contract_mod.commands(),
            else: []

        %{
          contract_env: %{
            ctx: ctx,
            workspace: workspace,
            tool_names: tool_names,
            commands: commands
          }
        }
      end

      for {hook, arity} <- ExtensionContract.hooks(),
          function_exported?(contract_mod, hook, arity) do
        case Keyword.fetch(@contract_known_bugs, hook) do
          {:ok, _reason} -> @tag :known_bug
          :error -> :ok
        end

        property "#{inspect(contract_mod)} #{hook}/#{arity} returns its callback type", %{
          contract_env: env
        } do
          check all(
                  args <- ExtensionContract.args(unquote(hook), env),
                  max_runs: @contract_max_runs
                ) do
            ExtensionContract.assert_contract(@contract_mod, unquote(hook), args)
          end
        end
      end
    end
  end
end
