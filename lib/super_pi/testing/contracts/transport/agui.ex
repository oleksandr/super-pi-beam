defmodule SuperPi.Testing.Contracts.Transport.AGUI do
  @moduledoc """
  `SuperPi.Testing.Contracts.Transport` adapter for AG-UI (`POST /agui/v1/run`, server-sent
  events). A session is a thread id. `TEXT_MESSAGE_CONTENT` events are the streamed text and
  `TOOL_CALL_START` events are the tool events.
  """

  @behaviour SuperPi.Testing.Contracts.Transport

  import Plug.Conn
  import Plug.Test

  alias SuperPi.Gateway.Router

  @impl true
  def id, do: "agui"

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
    %{thread_id: "contract-#{SuperPi.Id.unique()}", harness: opts.harness, runs: 0}
  end

  @impl true
  def prompt(session, text, _opts) do
    run = session.runs + 1

    body = %{
      "threadId" => session.thread_id,
      "runId" => "run-#{run}",
      "messages" => [%{"id" => "m#{run}", "role" => "user", "content" => text}],
      "forwardedProps" => %{"harness" => session.harness}
    }

    conn =
      :post
      |> conn("/agui/v1/run", Jason.encode!(body))
      |> put_req_header("content-type", "application/json")
      |> Router.call(Router.init([]))

    if conn.status != 200, do: raise("AG-UI answered #{conn.status}: #{conn.resp_body}")

    events =
      for "data: " <> json <- String.split(conn.resp_body, "\n\n", trim: true),
          do: Jason.decode!(json)

    unless match?(%{"type" => "RUN_FINISHED"}, List.last(events)),
      do: raise("AG-UI run did not finish: #{inspect(List.last(events))}")

    chunks = for %{"type" => "TEXT_MESSAGE_CONTENT", "delta" => d} <- events, do: d
    tools = for %{"type" => "TOOL_CALL_START", "toolCallName" => name} <- events, do: name

    {%{text: Enum.join(chunks), chunks: chunks, tools: tools}, %{session | runs: run}}
  end

  @impl true
  def close(_session), do: :ok
end
