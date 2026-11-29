defmodule SuperPi.Testing.Contracts.Transport.ACP do
  @moduledoc """
  `SuperPi.Testing.Contracts.Transport` adapter for ACP (`SuperPi.ACP.Server`) over a fake
  client. The server writes its lines to the test process. Message chunks of
  `session/update` are the streamed text, and `tool_call` updates are the tool events.
  """

  @behaviour SuperPi.Testing.Contracts.Transport

  alias SuperPi.ACP.Server

  @timeout 10_000

  @impl true
  def id, do: "acp"

  @impl true
  def capabilities do
    %{
      prompt: :supported,
      tool_call: :supported,
      streaming: :supported,
      tool_events: :supported,
      session_continuity: :supported
    }
  end

  @impl true
  def open(opts) do
    me = self()

    {:ok, server} =
      Server.start_link(send: fn line -> send(me, {:acp_out, Jason.decode!(line)}) end)

    session = %{server: server, next_id: 1}

    {_response, session, _notes} =
      request(session, "initialize", %{"protocolVersion" => 1, "clientCapabilities" => %{}})

    {%{"result" => %{"sessionId" => sid}}, session, _notes} =
      request(session, "session/new", %{
        "cwd" => File.cwd!(),
        "mcpServers" => [],
        "_meta" => %{"harness" => opts.harness}
      })

    Map.put(session, :session_id, sid)
  end

  @impl true
  def prompt(session, text, _opts) do
    {response, session, notes} =
      request(session, "session/prompt", %{
        "sessionId" => session.session_id,
        "prompt" => [%{"type" => "text", "text" => text}]
      })

    unless match?(%{"result" => %{"stopReason" => "end_turn"}}, response),
      do: raise("session/prompt did not end the turn: #{inspect(response)}")

    updates = for %{"method" => "session/update", "params" => %{"update" => u}} <- notes, do: u

    chunks =
      for %{"sessionUpdate" => "agent_message_chunk", "content" => %{"text" => t}} <- updates,
          do: t

    tools =
      for %{"sessionUpdate" => "tool_call", "title" => title} <- updates,
          do: title |> String.split([":", " "], parts: 2) |> hd()

    {%{text: Enum.join(chunks), chunks: chunks, tools: tools}, session}
  end

  defp request(%{server: server, next_id: id} = session, method, params) do
    line =
      Jason.encode!(%{"jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params})

    send(server, {:acp_line, line})
    {response, notes} = await(id, [])
    {response, %{session | next_id: id + 1}, notes}
  end

  defp await(id, seen) do
    receive do
      {:acp_out, %{"id" => ^id} = message} -> {message, Enum.reverse(seen)}
      {:acp_out, other} -> await(id, [other | seen])
    after
      @timeout -> raise "no ACP response to request #{id}; saw #{inspect(Enum.reverse(seen))}"
    end
  end

  @impl true
  def close(%{server: server}) do
    if Process.alive?(server), do: GenServer.stop(server)
    :ok
  end
end
