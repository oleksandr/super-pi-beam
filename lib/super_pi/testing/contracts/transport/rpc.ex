defmodule SuperPi.Testing.Contracts.Transport.RPC do
  @moduledoc """
  `SuperPi.Testing.Contracts.Transport` adapter for JSON-RPC (`SuperPi.RPC.Server`). It drives
  the request handler directly. The answer is the last assistant message of `session.context`.

  Text chunks and tool events reach an RPC client as `session.event` notifications after
  `session.watch`. The handler has no sink for them, so this adapter does not cover them.
  """

  @behaviour SuperPi.Testing.Contracts.Transport

  alias SuperPi.RPC.Server
  alias SuperPi.Testing.Contracts.Transport

  @impl true
  def id, do: "rpc"

  @impl true
  def capabilities do
    watch = "events arrive as session.event notifications after session.watch"

    %{
      prompt: :supported,
      tool_call: :supported,
      streaming: {:unsupported, watch},
      tool_events: {:unsupported, watch},
      session_continuity: :supported
    }
  end

  @impl true
  def open(opts) do
    {%{"result" => %{"conversation_id" => conv_id}}, state, _} =
      call(Server.new_client_state(), 1, "session.open", %{"harness" => opts.harness})

    %{state: state, conversation_id: conv_id, next_id: 2}
  end

  @impl true
  def prompt(session, text, _opts) do
    %{state: state, conversation_id: conv_id, next_id: id} = session

    {%{"result" => %{"status" => "ok"}}, state, _} =
      call(state, id, "session.submit", %{"conversation_id" => conv_id, "text" => text})

    {%{"result" => %{"messages" => messages}}, state, _} =
      call(state, id + 1, "session.context", %{"conversation_id" => conv_id})

    answer =
      messages
      |> Enum.filter(&(&1["role"] == "assistant"))
      |> List.last()
      |> Transport.text_of()

    {%{text: answer, chunks: nil, tools: nil}, %{session | state: state, next_id: id + 2}}
  end

  defp call(state, id, method, params) do
    payload = %{"jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params}
    Server.handle_rpc_payload(Jason.encode!(payload), state)
  end

  @impl true
  def close(_session), do: :ok
end
