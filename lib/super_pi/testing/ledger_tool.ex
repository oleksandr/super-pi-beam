# Compiled only for tests, or when the host app sets `config :super_pi, :testing, true`.
if Mix.env() == :test or Application.compile_env(:super_pi, :testing, false) do
  defmodule SuperPi.Testing.LedgerTool do
    @moduledoc """
    Test plugin that declares the tool `ledger_apply`, a side effect that a test can count.

    Each call records `{conversation_id, tool_call_id, key}` in an ETS table that the test owns and
    returns how many times the key was applied. A test turns "a tool runs at most once" into
    `SuperPi.Testing.LedgerAssertions.assert_applied_once/2`.

        ledger = SuperPi.Testing.LedgerTool.new()
        extensions = [SuperPi.Testing.LedgerTool.extension(ledger, block: {:after_effect, self()})]

    `new/0` creates the ledger. `extension/2` returns the entry for the `:extensions` option of the
    machine. The model calls the tool with the argument `"key"`.

    Options of `extension/2`:

      * `:block` - `{stage, pid}` with `stage` `:before_effect` or `:after_effect`. The tool sends
        `{:ledger_blocked, stage, key, tool_pid}` to `pid` and waits for the message `:release`.
        With `:after_effect` the side effect is recorded and the result is not yet returned: the
        window in which a test kills the machine.
      * `:fail_on_call` - the tool fails before the side effect on its nth call for a key (1 is the
        first call) and returns an error result. The ledger stays unchanged.
      * `:crash_after_effect` - when `true`, the tool process raises after the side effect and
        before the result. The machine records a crashed tool result.

    The tool runs in `wrap_tool`, so the plugin works with every `:tool_executor`.
    """

    use SuperPi.Extension

    @tool_name "ledger_apply"

    @tool_spec %{
      "name" => @tool_name,
      "effects" => ["state_write"],
      "description" => "Applies a key to the test ledger and returns how often it was applied.",
      "parameters" => %{
        "type" => "object",
        "properties" => %{"key" => %{"type" => "string", "description" => "Key to apply"}},
        "required" => ["key"]
      }
    }

    @typedoc "A ledger: the record table and the per-key call counters."
    @type ledger :: %{table: :ets.tid(), keys: :ets.tid()}

    @typedoc "One record of the ledger."
    @type ledger_record ::
            {conversation_id :: term(), tool_call_id :: String.t(), key :: String.t()}

    @doc "Name of the tool."
    @spec tool_name() :: String.t()
    def tool_name, do: @tool_name

    @doc """
    Creates a ledger. The calling process owns its tables, and they end with it.
    """
    @spec new() :: ledger()
    def new do
      %{
        table: :ets.new(:ledger, [:public, :duplicate_bag]),
        keys: :ets.new(:ledger_calls, [:public, :set])
      }
    end

    @doc "The entry for the `:extensions` option of the machine. See the moduledoc for the options."
    @spec extension(ledger(), keyword()) :: {module(), keyword()}
    def extension(ledger, opts \\ []), do: {__MODULE__, Keyword.put(opts, :ledger, ledger)}

    @doc "The records of `key`, in order of arrival."
    @spec applied(ledger(), String.t()) :: [ledger_record()]
    def applied(%{table: table}, key), do: :ets.match_object(table, {:_, :_, key})

    @doc "How many times `key` was applied."
    @spec count(ledger(), String.t()) :: non_neg_integer()
    def count(ledger, key), do: length(applied(ledger, key))

    @impl true
    def before_agent_start(agent_cfg, _ctx) do
      tools = Map.get(agent_cfg, "tools") || []

      if Enum.any?(tools, &(&1["name"] == @tool_name)),
        do: {:ok, agent_cfg},
        else: {:ok, Map.put(agent_cfg, "tools", tools ++ [@tool_spec])}
    end

    @impl true
    def wrap_tool(@tool_name, args, _next, ctx) do
      opts = ctx.config
      ledger = Keyword.fetch!(opts, :ledger)
      key = to_string(args["key"])
      call_no = call_number(ledger, key)

      if opts[:fail_on_call] == call_no do
        error_result("injected failure on call #{call_no} for #{key}")
      else
        block(opts[:block], :before_effect, key)
        :ets.insert(ledger.table, {ctx.conversation_id, ctx.tool_call_id, key})
        block(opts[:block], :after_effect, key)

        if opts[:crash_after_effect], do: raise("injected crash after the effect of #{key}")

        count = count(ledger, key)

        %{
          "output" => "applied #{key} #{count} time(s)",
          "structured_output" => %{"count" => count},
          "details" => %{"key" => key, "count" => count}
        }
      end
    end

    def wrap_tool(_name, args, next, _ctx), do: next.(args)

    defp call_number(%{keys: keys}, key), do: :ets.update_counter(keys, key, 1, {key, 0})

    defp block({stage, pid}, stage, key) do
      send(pid, {:ledger_blocked, stage, key, self()})

      receive do
        :release -> :ok
      after
        15_000 -> raise "ledger tool was not released"
      end
    end

    defp block(_opt, _stage, _key), do: :ok

    defp error_result(message) do
      %{"is_error" => true, "output" => message, "structured_output" => nil, "details" => %{}}
    end
  end
end
