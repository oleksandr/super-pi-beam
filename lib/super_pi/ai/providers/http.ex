defmodule SuperPi.AI.Providers.HTTP do
  @moduledoc """
  Streams one request to an SSE model API and normalizes the events (`SuperPi.AI.StreamNormalizer`).
  Shared by the Anthropic and OpenAI providers.

  Returns what `SuperPi.AI.Provider.generate/2` returns, plus `{:retry_after, ms}` for a failure
  that `SuperPi.AI.Retry` classes as retryable. The conversation machine turns it into a backoff.
  The option `:attempt` is the number of retries so far. It sets the ceiling of the backoff.

  Req's own retry is off. The machine owns retries (backoff, cap, durable state), and a second
  layer of retries would repeat a request the first one already counted.
  """

  require Logger

  alias SuperPi.AI.{Retry, StreamNormalizer}

  # The idle limit of one read. The whole call has its own deadline in the conversation machine.
  @default_timeout 120_000
  @error_body_bytes_max 64 * 1024

  @spec stream(atom(), String.t(), String.t(), list(), map(), keyword()) ::
          {:ok, map()} | {:retry_after, non_neg_integer()} | {:error, term()}
  def stream(provider, model, url, headers, body, opts \\ []) do
    on_delta = Keyword.get(opts, :on_delta, fn _ -> :ok end)
    attempt = Keyword.get(opts, :attempt, 0)
    init = StreamNormalizer.new(provider, model)

    req_opts =
      [
        headers: headers,
        json: body,
        retry: false,
        receive_timeout: @default_timeout,
        into: fn {:data, chunk}, {req, resp} ->
          {:cont, {req, feed(resp, chunk, init, on_delta)}}
        end
      ] ++ SuperPi.Config.get(:ai_req_options, [])

    case Req.post(url, req_opts) do
      {:ok, %Req.Response{status: 200} = resp} ->
        finish(provider, model, resp, init, on_delta, attempt)

      {:ok, %Req.Response{status: status} = resp} ->
        if Retry.retryable_status?(status) do
          Logger.warning("[#{provider}] HTTP #{status}; retrying")
          {:retry_after, Retry.backoff_ms(attempt, Retry.retry_after_ms(resp))}
        else
          {:error, {:http_error, status, error_message(resp)}}
        end

      {:error, exception} ->
        if Retry.retryable_transport?(exception) do
          Logger.warning("[#{provider}] #{Exception.message(exception)}; retrying")
          {:retry_after, Retry.backoff_ms(attempt)}
        else
          {:error, {:request_failed, Exception.message(exception)}}
        end
    end
  end

  # A non-200 body is kept raw (it is JSON, not SSE); a 200 body goes through the normalizer.
  defp feed(%Req.Response{status: 200} = resp, chunk, init, on_delta) do
    st = Req.Response.get_private(resp, :normalizer, init)
    {events, next} = StreamNormalizer.feed_chunk(st, chunk)
    Enum.each(events, on_delta)

    resp
    |> Req.Response.put_private(:normalizer, next)
    |> track_markers(events)
  end

  defp feed(resp, chunk, _init, _on_delta) do
    raw = Req.Response.get_private(resp, :raw, "")

    if byte_size(raw) >= @error_body_bytes_max do
      resp
    else
      remaining = @error_body_bytes_max - byte_size(raw)
      part = if byte_size(chunk) > remaining, do: binary_part(chunk, 0, remaining), else: chunk
      Req.Response.put_private(resp, :raw, raw <> part)
    end
  end

  defp track_markers(resp, events) do
    Enum.reduce(events, resp, fn
      {:error, err}, acc ->
        if is_nil(Req.Response.get_private(acc, :stream_error)),
          do: Req.Response.put_private(acc, :stream_error, err),
          else: acc

      {:done, done}, acc ->
        Req.Response.put_private(acc, :stream_done, done)

      _other, acc ->
        acc
    end)
  end

  defp finish(provider, model, resp, init, on_delta, attempt) do
    st = Req.Response.get_private(resp, :normalizer, init)
    {flushed, final} = StreamNormalizer.flush(st)
    Enum.each(flushed, on_delta)
    resp = track_markers(resp, flushed)

    error = Req.Response.get_private(resp, :stream_error)
    done = Req.Response.get_private(resp, :stream_done)

    case {error, done} do
      {%{retryable: true} = err, _} ->
        Logger.warning("[#{provider}] retryable error in the stream: #{inspect(err.reason)}")
        {:retry_after, Retry.backoff_ms(attempt)}

      {nil, %{content: content}} ->
        {:ok,
         %{
           "role" => "assistant",
           "provider" => Atom.to_string(provider),
           "model" => model,
           "content" => content,
           "usage" => final.usage,
           "stop_reason" => final.stop_reason
         }}

      # The connection closed before the terminal event. The blocks may be cut anywhere, a tool
      # call's arguments too, so nothing of this attempt is used.
      {nil, nil} ->
        Logger.warning("[#{provider}] stream ended without its terminal event; retrying")
        {:retry_after, Retry.backoff_ms(attempt)}

      {err, _} ->
        {:error, {:stream_error, err}}
    end
  end

  # The provider's own message when the body is JSON with one (both APIs put it under error.message).
  defp error_message(resp) do
    raw = Req.Response.get_private(resp, :raw, "")

    case JSON.decode(raw) do
      {:ok, %{"error" => %{"message" => message}}} when is_binary(message) -> message
      {:ok, %{"error" => message}} when is_binary(message) -> message
      _ -> String.slice(raw, 0, 500)
    end
  end
end
