defmodule SuperPi.Testing.Contracts.Transport.Gateway do
  @moduledoc """
  `SuperPi.Testing.Contracts.Transport` adapter for the OpenAI-compatible HTTP gateway
  (`POST /v1/chat/completions`). A session is an `x-session-id` header. The chat completions API
  carries text only, so a client sees no tool events.
  """

  @behaviour SuperPi.Testing.Contracts.Transport

  import Plug.Conn
  import Plug.Test

  alias SuperPi.Gateway.Router

  @impl true
  def id, do: "gateway"

  @impl true
  def capabilities do
    %{
      prompt: :supported,
      tool_call: :supported,
      streaming: :supported,
      tool_events: {:unsupported, "chat completions carry text only, not tool events"},
      session_continuity: :supported
    }
  end

  @impl true
  def open(opts) do
    %{session_id: "contract-#{SuperPi.Id.unique()}", model: opts.harness}
  end

  @impl true
  def prompt(session, text, opts) do
    stream? = Keyword.get(opts, :stream, false)

    body = %{
      "model" => session.model,
      "messages" => [%{"role" => "user", "content" => text}],
      "stream" => stream?
    }

    conn =
      :post
      |> conn("/v1/chat/completions", Jason.encode!(body))
      |> put_req_header("content-type", "application/json")
      |> put_req_header("x-session-id", session.session_id)
      |> Router.call(Router.init([]))

    if conn.status != 200, do: raise("gateway answered #{conn.status}: #{conn.resp_body}")
    {reply(conn.resp_body, stream?), session}
  end

  defp reply(body, false) do
    decoded = Jason.decode!(body)
    %{text: get_in(decoded, ["choices", Access.at(0), "message", "content"]), chunks: nil}
  end

  defp reply(body, true) do
    chunks =
      for "data: " <> data <- String.split(body, "\n", trim: true),
          data != "[DONE]",
          content = get_in(Jason.decode!(data), ["choices", Access.at(0), "delta", "content"]),
          is_binary(content) and content != "",
          do: content

    %{text: Enum.join(chunks), chunks: chunks}
  end

  @impl true
  def close(_session), do: :ok
end
