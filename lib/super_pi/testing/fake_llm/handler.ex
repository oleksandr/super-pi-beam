# Compiled only for tests, or when the host app sets `config :super_pi, :testing, true`.
if Mix.env() == :test or Application.compile_env(:super_pi, :testing, false) do
  defmodule SuperPi.Testing.FakeLLM.Handler do
    @moduledoc false
    # The connection handler of `SuperPi.Testing.FakeLLM`. It reads one HTTP/1.1 request from the
    # socket, asks the server for the next turn, then plays the turn's steps on the socket.
    #
    # It writes HTTP itself instead of using Plug and Bandit, for two reasons. Plug rejects status
    # codes that are not in its table, and 529 (Anthropic "overloaded") is not. And a plug cannot
    # close the socket in the middle of a chunked body, which is the fault `:drop` has to produce.
    # Every response ends with `connection: close`, so the handler keeps no keep-alive state.

    use ThousandIsland.Handler

    alias SuperPi.Testing.FakeLLM
    alias SuperPi.Testing.FakeLLM.Wire
    alias ThousandIsland.Socket

    @impl ThousandIsland.Handler
    def handle_connection(_socket, opts), do: {:continue, %{opts: opts, buf: <<>>}}

    @impl ThousandIsland.Handler
    def handle_data(data, socket, %{buf: buf} = state) do
      buf = buf <> data

      case parse(buf) do
        :more ->
          {:continue, %{state | buf: buf}}

        {:ok, request} ->
          serve(socket, request, state.opts)
          {:close, state}
      end
    end

    # --- Request parsing ---

    defp parse(buf) do
      with {:ok, {:http_request, _method, {:abs_path, path}, _vsn}, rest} <-
             :erlang.decode_packet(:http_bin, buf, []),
           {:ok, headers, body_part} <- parse_headers(rest, []),
           length = headers |> Map.get("content-length", "0") |> String.to_integer(),
           true <- byte_size(body_part) >= length do
        raw = binary_part(body_part, 0, length)
        {:ok, %{path: path |> String.split("?") |> hd(), headers: headers, raw: raw}}
      else
        _ -> :more
      end
    end

    defp parse_headers(buf, acc) do
      case :erlang.decode_packet(:httph_bin, buf, []) do
        {:ok, {:http_header, _, name, _, value}, rest} ->
          parse_headers(rest, [{name |> to_string() |> String.downcase(), value} | acc])

        {:ok, :http_eoh, rest} ->
          {:ok, Map.new(acc), rest}

        _ ->
          :more
      end
    end

    # --- Serving ---

    defp serve(socket, parsed, opts) do
      format = Wire.format_for_path(parsed.path)

      request =
        Map.merge(parsed, %{
          format: format,
          body: decode(parsed.raw)
        })

      {turn, request} = GenServer.call(opts.server, {:request, request}, :infinity)

      ctx = %{
        server: opts.server,
        format: format,
        chunk_size: opts.chunk_size,
        request: request,
        socket: socket
      }

      if format == :unknown do
        respond(ctx, 404, [], "fake-llm: unknown endpoint #{request.path}")
      else
        play(expand(turn, request), %{wire: nil, auto_finish?: true}, ctx)
      end
    end

    defp decode(raw) do
      case Jason.decode(raw) do
        {:ok, body} -> body
        _ -> raw
      end
    end

    # `{:match, fun}` answers by request content. It may sit anywhere in a turn.
    defp expand(steps, request) do
      Enum.flat_map(steps, fn
        {:match, fun} -> expand(fun.(request), request)
        step -> [step]
      end)
    end

    # --- Playing a turn ---

    # A turn that never wrote a byte still answers with an empty reply.
    defp play([], %{auto_finish?: false} = st, ctx), do: end_stream(st, ctx)

    defp play([], st, ctx) do
      st = ensure_started(st, ctx)
      {bytes, _wire} = Wire.finish(st.wire)
      write_chunks(ctx, bytes)
      end_stream(st, ctx)
    end

    defp play([{:status, code} | rest], st, ctx), do: play([{:status, code, []} | rest], st, ctx)

    defp play([{:status, code, opts} | _rest], %{wire: nil}, ctx) do
      retry_after =
        case Keyword.get(opts, :retry_after) do
          nil -> []
          seconds -> [{"retry-after", to_string(seconds)}]
        end

      body =
        Keyword.get_lazy(opts, :body, fn ->
          message = Keyword.get(opts, :message, "fake-llm status #{code}")
          Wire.error_response(ctx.format, code, message)
        end)

      respond(ctx, code, Keyword.get(opts, :headers, []) ++ retry_after, body)
    end

    defp play([{:status, code, _opts} | _], _st, _ctx) do
      raise ArgumentError, "{:status, #{code}} must come before any streamed content"
    end

    defp play([{:delay, ms} | rest], st, ctx) do
      GenServer.call(ctx.server, {:delay, ms}, :infinity)
      play(rest, st, ctx)
    end

    defp play([:hang | rest], st, ctx) do
      GenServer.call(ctx.server, :hang, :infinity)
      play(rest, st, ctx)
    end

    # Closes the socket with no terminating chunk, the way a dropped network does. The bytes sent
    # so far are already with the client.
    defp play([:drop | _rest], _st, ctx), do: Socket.close(ctx.socket)

    # Ends the stream cleanly but early: the body is complete and has no terminal event.
    defp play([:truncate | _rest], st, ctx), do: st |> ensure_started(ctx) |> end_stream(ctx)

    defp play([{:raw, chunks} | rest], st, ctx) do
      st = ensure_started(%{st | auto_finish?: false}, ctx, wire?: false)
      Enum.each(chunks, &write_chunks(ctx, &1))
      play(rest, st, ctx)
    end

    defp play([step | rest], st, ctx) do
      st = ensure_started(st, ctx)
      {bytes, wire} = Wire.step(st.wire, normalize(step))
      write_chunks(ctx, bytes)
      play(rest, %{st | wire: wire}, ctx)
    end

    defp normalize({:tool_call, name, args}), do: {:tool_call, nil, name, args}
    defp normalize(step), do: step

    defp ensure_started(st, ctx, opts \\ [])

    defp ensure_started(%{wire: nil} = st, ctx, opts) do
      model = (is_map(ctx.request.body) && ctx.request.body["model"]) || "fake-model"
      wire = Wire.new(ctx.format, model)

      send_head(ctx, 200, [
        {"content-type", "text/event-stream"},
        {"transfer-encoding", "chunked"},
        {"connection", "close"}
      ])

      if Keyword.get(opts, :wire?, true) do
        {bytes, wire} = Wire.start(wire)
        write_chunks(ctx, bytes)
        %{st | wire: wire}
      else
        %{st | wire: wire}
      end
    end

    defp ensure_started(st, _ctx, _opts), do: st

    # --- Writing ---

    defp respond(ctx, status, headers, body) do
      headers = [
        {"content-length", to_string(byte_size(body))},
        {"connection", "close"} | headers
      ]

      send_head(ctx, status, headers)
      Socket.send(ctx.socket, body)
      Socket.close(ctx.socket)
    end

    defp send_head(ctx, status, headers) do
      lines = Enum.map(headers, fn {k, v} -> [k, ": ", v, "\r\n"] end)

      Socket.send(ctx.socket, [
        "HTTP/1.1 ",
        to_string(status),
        " ",
        reason(status),
        "\r\n",
        lines,
        "\r\n"
      ])
    end

    defp reason(status) do
      Plug.Conn.Status.reason_phrase(status)
    rescue
      ArgumentError -> "Unknown"
    end

    # `:chunk_size` cuts every write into pieces, each its own HTTP chunk, so chunk borders fall
    # inside lines and events.
    defp write_chunks(ctx, bytes) do
      bytes
      |> IO.iodata_to_binary()
      |> FakeLLM.split(ctx.chunk_size)
      |> Enum.each(fn
        "" ->
          :ok

        piece ->
          Socket.send(ctx.socket, [Integer.to_string(byte_size(piece), 16), "\r\n", piece, "\r\n"])
      end)
    end

    defp end_stream(_st, ctx) do
      Socket.send(ctx.socket, "0\r\n\r\n")
      Socket.close(ctx.socket)
    end
  end
end
