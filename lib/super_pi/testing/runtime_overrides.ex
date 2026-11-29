# Compiled only for tests, or when the host app sets `config :super_pi, :testing, true`.
if Mix.env() == :test or Application.compile_env(:super_pi, :testing, false) do
  defmodule SuperPi.Testing.RuntimeOverrides do
    @moduledoc """
    Installs `SuperPi.RuntimeOverrides` for one test, so gateway, RPC, ACP, MCP and CLI sessions
    use the given fakes. The map is global: tests that install it must not be `async: true`.
    `install!/1` restores the previous value when the test ends.
    """

    @doc "Sets `:runtime_overrides` (keys: `:llm_responder`, `:tool_executor`, `:command_runner`)."
    @spec install!(keyword() | map()) :: :ok
    def install!(overrides) do
      previous = Application.fetch_env(:super_pi, :runtime_overrides)
      Application.put_env(:super_pi, :runtime_overrides, Map.new(overrides))

      ExUnit.Callbacks.on_exit(fn ->
        case previous do
          {:ok, v} -> Application.put_env(:super_pi, :runtime_overrides, v)
          :error -> Application.delete_env(:super_pi, :runtime_overrides)
        end
      end)
    end

    @doc """
    A scripted turn with one tool call. The responder calls `tool_name` once, then answers
    `final_text`. The executor records each call as `{:tool_called, name, args}` to `test_pid`.
    Returns `[llm_responder: ..., tool_executor: ...]` for `install!/1`.
    """
    @spec scripted_tool_turn(pid(), String.t(), map(), String.t()) :: keyword()
    def scripted_tool_turn(test_pid, tool_name, args, final_text) do
      [
        llm_responder: tool_then_text_responder(tool_name, args, final_text),
        tool_executor: fn name, call_args, _ctx ->
          send(test_pid, {:tool_called, name, call_args})
          %{"output" => "tool output", "details" => %{}}
        end
      ]
    end

    defp tool_then_text_responder(tool_name, args, final_text) do
      fn payload, _ctx ->
        if Enum.any?(payload.messages, &(&1["role"] == "tool")) do
          {:ok, assistant([%{"type" => "text", "text" => final_text}])}
        else
          call = %{
            "type" => "tool_call",
            "id" => "call_1",
            "name" => tool_name,
            "arguments" => args
          }

          {:ok, assistant([call])}
        end
      end
    end

    defp assistant(content), do: %{"role" => "assistant", "content" => content}
  end
end
