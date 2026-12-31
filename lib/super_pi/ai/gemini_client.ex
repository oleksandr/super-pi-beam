defmodule SuperPi.AI.GeminiClient do
  @moduledoc """
  Direct Google Generative AI (Gemini) client with SSE streaming, tool-calling schemas,
  and cross-provider model normalization (`spec.md` §3).

  Communicates via `Req` using Gemini's official `streamGenerateContent?alt=sse` endpoint:
  - Model defaults to `gemini-3-flash-preview` or `gemini-2.5-flash`.
  - Normalizes tool declarations from OpenAI/JSON-schema into Gemini function declaration specs.
  - Automatically translates tool calls and results between SuperPi standard messages and Gemini `parts`.
  """

  alias SuperPi.AI.{Retry, StreamNormalizer, ToolSchemas}

  @default_gemini_model "gemini-3-flash-preview"
  @api_base "https://generativelanguage.googleapis.com/v1beta/models"

  # `config :super_pi, :gemini_base_url` replaces the endpoint, like `:anthropic_base_url` and
  # `:openai_base_url`. Tests point it at `SuperPi.Testing.FakeLLM`.
  defp api_base do
    String.trim_trailing(SuperPi.Config.get(:gemini_base_url, @api_base), "/")
  end

  @doc """
  Returns the active Google Gemini API key from system environment or config.
  """
  def api_key do
    case SuperPi.Config.env("GEMINI_API_KEY") do
      key when is_binary(key) and key != "" ->
        key

      _ ->
        case SuperPi.Config.get(:gemini_api_key) do
          key when is_binary(key) and key != "" -> key
          _ -> nil
        end
    end
  end

  @doc """
  Returns true if a valid Gemini API key is configured and not running under mock LLM mode.
  """
  def configured? do
    if SuperPi.Config.get(:mock_llm, false) do
      false
    else
      case api_key() do
        k when is_binary(k) and byte_size(k) > 0 -> true
        _ -> false
      end
    end
  end

  @doc """
  Streams a generation request to the live Gemini API (`streamGenerateContent?alt=sse`),
  normalizing SSE chunks through `SuperPi.AI.StreamNormalizer`, and optionally invokes
  `on_delta.(event)` as tokens stream in.
  """
  def generate(payload, opts \\ []) when is_map(payload) do
    case api_key() do
      nil -> {:error, :missing_gemini_api_key}
      key -> stream_generate(payload, key, opts)
    end
  end

  @error_body_bytes_max 64 * 1024

  defp stream_generate(payload, key, opts) do
    model = normalize_gemini_model(Map.get(payload, :model, @default_gemini_model))
    on_delta = Keyword.get(opts, :on_delta, fn _ev -> :ok end)
    attempt = Keyword.get(opts, :attempt, 0)
    url = "#{api_base()}/#{model}:streamGenerateContent?alt=sse"
    headers = [{"x-goog-api-key", key}]
    body = build_gemini_body(payload)
    normalizer_init = StreamNormalizer.new(:google, model)

    # Use Req with finch/into callback to process SSE chunks live.
    res =
      Req.post(url,
        headers: headers,
        json: body,
        retry: false,
        receive_timeout: 60_000,
        into: stream_chunk_handler(normalizer_init, on_delta)
      )

    handle_generate_response(res, model, normalizer_init, on_delta, attempt)
  end

  defp stream_chunk_handler(normalizer_init, on_delta) do
    fn {:data, chunk}, {req, resp} ->
      resp =
        if resp.status == 200 do
          st = Req.Response.get_private(resp, :normalizer, normalizer_init)
          {events, next_st} = StreamNormalizer.feed_chunk(st, chunk)
          Enum.each(events, on_delta)

          resp
          |> Req.Response.put_private(:normalizer, next_st)
          |> track_stream_markers(events)
        else
          append_error_raw(resp, chunk)
        end

      {:cont, {req, resp}}
    end
  end

  defp append_error_raw(resp, chunk) do
    raw = Req.Response.get_private(resp, :raw_chunks, "")

    if byte_size(raw) >= @error_body_bytes_max do
      resp
    else
      remaining = @error_body_bytes_max - byte_size(raw)
      part = if byte_size(chunk) > remaining, do: binary_part(chunk, 0, remaining), else: chunk
      Req.Response.put_private(resp, :raw_chunks, raw <> part)
    end
  end

  defp track_stream_markers(resp, events) do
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

  defp handle_generate_response(
         {:ok, %Req.Response{status: 200} = resp},
         model,
         normalizer_init,
         on_delta,
         attempt
       ) do
    finalize_stream_response(resp, model, normalizer_init, on_delta, attempt)
  end

  defp handle_generate_response(
         {:ok, %Req.Response{status: status, body: err_body} = resp},
         _model,
         _normalizer_init,
         _on_delta,
         attempt
       ) do
    if Retry.retryable_status?(status) do
      {:retry_after, Retry.backoff_ms(attempt, Retry.retry_after_ms(resp))}
    else
      raw = Req.Response.get_private(resp, :raw_chunks, "")
      {:error, {:gemini_http_error, status, err_body, raw}}
    end
  end

  defp handle_generate_response({:error, exception}, _model, _normalizer_init, _on_delta, attempt) do
    if Retry.retryable_transport?(exception),
      do: {:retry_after, Retry.backoff_ms(attempt)},
      else: {:error, exception}
  end

  defp finalize_stream_response(resp, model, normalizer_init, on_delta, attempt) do
    st = Req.Response.get_private(resp, :normalizer, normalizer_init)
    {flush_evs, final_st} = StreamNormalizer.flush(st)
    Enum.each(flush_evs, on_delta)
    resp = track_stream_markers(resp, flush_evs)

    error = Req.Response.get_private(resp, :stream_error)
    done = Req.Response.get_private(resp, :stream_done)

    build_stream_result(error, done, model, final_st.usage, attempt)
  end

  defp build_stream_result(%{retryable: true}, _done, _model, _usage, attempt) do
    {:retry_after, Retry.backoff_ms(attempt)}
  end

  # The stream ended before a `finishReason`: the answer may be cut, so retry it.
  defp build_stream_result(nil, nil, _model, _usage, attempt) do
    {:retry_after, Retry.backoff_ms(attempt)}
  end

  defp build_stream_result(nil, done_payload, model, usage, _attempt) do
    {:ok,
     %{
       "role" => "assistant",
       "provider" => "google",
       "model" => model,
       "content" => done_payload.content,
       "usage" => usage
     }}
  end

  defp build_stream_result(err, _done, _model, _usage, _attempt) do
    {:error, err}
  end

  @doc """
  Translates a `SuperPi` provider payload (`messages`, `system_sections`, `tools`) into the
  Google Gemini `generateContent` JSON structure.
  """
  def build_gemini_body(payload) do
    system_text =
      payload
      |> Map.get(:system_sections, [])
      |> Enum.map(fn s -> Map.get(s, "content") || Map.get(s, :content, "") end)
      |> Enum.reject(&(&1 == ""))
      |> Enum.join("\n\n")

    contents = build_gemini_contents(Map.get(payload, :messages, []))

    tools = Map.get(payload, :tools, [])

    base = %{
      "contents" => contents
    }

    base =
      if system_text != "" do
        Map.put(base, "systemInstruction", %{"parts" => [%{"text" => system_text}]})
      else
        base
      end

    base =
      if tools != [] do
        decls = Enum.map(tools, &to_gemini_function_declaration/1)
        Map.put(base, "tools", [%{"functionDeclarations" => decls}])
      else
        base
      end

    case Map.get(payload, :json_schema) || Map.get(payload, "json_schema") do
      schema when is_map(schema) and map_size(schema) > 0 ->
        Map.put(base, "generationConfig", %{
          "responseMimeType" => "application/json",
          "responseSchema" => to_gemini_schema(schema)
        })

      _ ->
        base
    end
  end

  defp build_gemini_contents(messages) when is_list(messages) do
    tool_name_map = build_tool_name_map(messages)

    messages
    |> Enum.reduce([], &accumulate_gemini_content(&1, &2, tool_name_map))
    |> Enum.reverse()
  end

  defp accumulate_gemini_content(msg, acc, tool_name_map) do
    role = Map.get(msg, "role") || Map.get(msg, :role)

    if to_string(role) == "tool" do
      part = build_tool_response_part(msg, tool_name_map)
      prepend_tool_response_part(acc, part)
    else
      prepend_non_nil_content(acc, to_gemini_content(msg))
    end
  end

  defp build_tool_response_part(msg, tool_name_map) do
    call_id = Map.get(msg, "tool_call_id") || Map.get(msg, :tool_call_id)
    name = Map.get(msg, "name") || Map.get(msg, :name) || Map.get(tool_name_map, call_id, "tool")
    output = Map.get(msg, "content") || Map.get(msg, :content, "")
    resp_body = if is_map(output), do: output, else: %{"result" => format_tool_result(output)}

    %{"functionResponse" => %{"name" => name, "response" => resp_body}}
  end

  defp prepend_tool_response_part(
         [%{"role" => "user", "parts" => existing_parts} = last | rest] = acc,
         part
       ) do
    if Enum.any?(existing_parts, &Map.has_key?(&1, "functionResponse")) do
      [%{last | "parts" => existing_parts ++ [part]} | rest]
    else
      [%{"role" => "user", "parts" => [part]} | acc]
    end
  end

  defp prepend_tool_response_part(acc, part) do
    [%{"role" => "user", "parts" => [part]} | acc]
  end

  defp prepend_non_nil_content(acc, nil), do: acc
  defp prepend_non_nil_content(acc, content), do: [content | acc]

  defp build_tool_name_map(messages) do
    Enum.reduce(messages, %{}, fn msg, acc ->
      content = Map.get(msg, "content") || Map.get(msg, :content)
      collect_tool_names(content, acc)
    end)
  end

  defp collect_tool_names(blocks, acc) when is_list(blocks) do
    Enum.reduce(blocks, acc, &put_tool_call_name/2)
  end

  defp collect_tool_names(_other, acc), do: acc

  defp put_tool_call_name(%{"type" => "tool_call", "id" => id, "name" => name}, acc)
       when is_binary(id) do
    Map.put(acc, id, name)
  end

  defp put_tool_call_name(%{type: "tool_call", id: id, name: name}, acc) when is_binary(id) do
    Map.put(acc, id, name)
  end

  defp put_tool_call_name(_block, acc), do: acc

  defp format_tool_result(output) when is_binary(output), do: output

  defp format_tool_result(output) when is_map(output) or is_list(output) do
    output |> JSON.encode!() |> IO.iodata_to_binary()
  rescue
    _ -> inspect(output)
  end

  defp format_tool_result(output), do: to_string(output)

  defp to_gemini_content(%{"role" => "user", "content" => blocks}) when is_list(blocks) do
    parts =
      blocks
      |> Enum.map(fn
        %{"type" => "text", "text" => t} ->
          %{"text" => t}

        %{type: "text", text: t} ->
          %{"text" => t}

        %{"type" => "image", "source" => src} when is_map(src) ->
          media_type = Map.get(src, "media_type") || Map.get(src, :media_type, "image/png")
          data = Map.get(src, "data") || Map.get(src, :data, "")
          %{"inlineData" => %{"mimeType" => media_type, "data" => data}}

        %{type: "image", source: src} when is_map(src) ->
          media_type = Map.get(src, "media_type") || Map.get(src, :media_type, "image/png")
          data = Map.get(src, "data") || Map.get(src, :data, "")
          %{"inlineData" => %{"mimeType" => media_type, "data" => data}}

        other ->
          %{"text" => inspect(other)}
      end)

    %{"role" => "user", "parts" => parts}
  end

  defp to_gemini_content(%{"role" => "user", "content" => text}) when is_binary(text) do
    %{"role" => "user", "parts" => [%{"text" => text}]}
  end

  defp to_gemini_content(%{"role" => "assistant", "content" => blocks}) when is_list(blocks) do
    parts =
      blocks
      |> Enum.map(fn
        %{"type" => "thinking", "thinking" => t, "signature" => sig} ->
          base = %{"thought" => true, "text" => t}
          if sig, do: Map.put(base, "thoughtSignature", sig), else: base

        %{"type" => "text", "text" => t} = b ->
          base = %{"text" => t}

          if b["thoughtSignature"],
            do: Map.put(base, "thoughtSignature", b["thoughtSignature"]),
            else: base

        %{"type" => "tool_call", "name" => name, "arguments" => args} = b ->
          base = %{"functionCall" => %{"name" => name, "args" => args || %{}}}

          if b["thoughtSignature"],
            do: Map.put(base, "thoughtSignature", b["thoughtSignature"]),
            else: base

        _ ->
          nil
      end)
      |> Enum.reject(&is_nil/1)

    if parts == [], do: nil, else: %{"role" => "model", "parts" => parts}
  end

  defp to_gemini_content(_), do: nil

  defp to_gemini_function_declaration(%{"name" => name} = tool) do
    %{
      "name" => name,
      "description" => Map.get(tool, "description", "Execute #{name}"),
      "parameters" => tool |> ToolSchemas.parameters(name) |> to_gemini_schema()
    }
  end

  # Gemini takes an OpenAPI subset of JSON Schema: upper-case type names, one type per schema,
  # and no keys outside that subset (`additionalProperties`, `$schema` and the like are refused).
  @gemini_schema_keys ~w(type format title description nullable enum minItems maxItems minProperties
                         maxProperties minLength maxLength pattern minimum maximum default example
                         propertyOrdering required)

  @schema_depth_max 16

  @doc false
  def to_gemini_schema(schema), do: to_gemini_schema(schema, @schema_depth_max)

  defp to_gemini_schema(_schema, depth_remaining) when depth_remaining <= 0 do
    %{"type" => "OBJECT"}
  end

  defp to_gemini_schema(%{} = schema, depth_remaining) do
    {type, nullable?} = gemini_type(Map.get(schema, "type"))
    next_depth = depth_remaining - 1

    schema
    |> Map.take(@gemini_schema_keys)
    |> put_present("type", type)
    |> then(&if(nullable?, do: Map.put(&1, "nullable", true), else: &1))
    |> put_present(
      "properties",
      map_values(Map.get(schema, "properties"), &to_gemini_schema(&1, next_depth))
    )
    |> put_present(
      "items",
      if(is_map(schema["items"]), do: to_gemini_schema(schema["items"], next_depth))
    )
    |> put_present(
      "anyOf",
      if(is_list(schema["anyOf"]),
        do: Enum.map(schema["anyOf"], &to_gemini_schema(&1, next_depth))
      )
    )
  end

  defp to_gemini_schema(_other, _depth_remaining), do: %{"type" => "OBJECT", "properties" => %{}}

  defp gemini_type(type) when is_binary(type), do: {String.upcase(type), false}

  defp gemini_type(types) when is_list(types) do
    case Enum.reject(types, &(&1 == "null")) do
      [type | _] -> {String.upcase(type), "null" in types}
      [] -> {nil, true}
    end
  end

  defp gemini_type(_), do: {nil, false}

  defp map_values(%{} = map, fun), do: Map.new(map, fn {k, v} -> {k, fun.(v)} end)
  defp map_values(_, _fun), do: nil

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  defp normalize_gemini_model(model) when is_binary(model) do
    cleaned =
      model
      |> String.replace_prefix("models/", "")
      |> String.replace_prefix("google/", "")

    valid_model =
      if String.starts_with?(cleaned, "gemini-") do
        cleaned
      else
        @default_gemini_model
      end

    URI.encode(valid_model, fn ch ->
      ch in ?a..?z or ch in ?A..?Z or ch in ?0..?9 or ch in [?-, ?_]
    end)
  end

  defp normalize_gemini_model(_), do: @default_gemini_model
end
