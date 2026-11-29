defmodule SuperPi.Testing.Contracts.Transport.MCP do
  @moduledoc """
  `SuperPi.Testing.Contracts.Transport` adapter for MCP (`SuperPi.MCP.Server`). A prompt is a
  `harness_task` call. Every call opens a new conversation, and the result is the final text, so
  the transport has no streaming, no tool events and no session.
  """

  @behaviour SuperPi.Testing.Contracts.Transport

  alias SuperPi.MCP.Server

  @impl true
  def id, do: "mcp"

  @impl true
  def capabilities do
    %{
      prompt: :supported,
      tool_call: :supported,
      streaming: {:unsupported, "harness_task returns one result when the task ends"},
      tool_events: {:unsupported, "harness_task returns the final text only"},
      session_continuity: {:unsupported, "every harness_task call starts a new conversation"}
    }
  end

  @impl true
  def open(opts), do: %{state: %{}, harness: opts.harness, next_id: 1}

  @impl true
  def prompt(session, text, _opts) do
    request = %{
      "jsonrpc" => "2.0",
      "id" => session.next_id,
      "method" => "tools/call",
      "params" => %{
        "name" => "harness_task",
        "arguments" => %{"prompt" => text, "harness" => session.harness}
      }
    }

    {:reply, %{"result" => result}, state} =
      Server.handle_mcp_line(Jason.encode!(request), session.state)

    if result["isError"] == true, do: raise("harness_task failed: #{inspect(result)}")
    text = Enum.map_join(result["content"], "", &(&1["text"] || ""))

    {%{text: text, chunks: nil, tools: nil},
     %{session | state: state, next_id: session.next_id + 1}}
  end

  @impl true
  def close(_session), do: :ok
end
