defmodule SuperPi.AI.StreamNormalizer do
  @moduledoc """
  Unified multi-provider LLM SSE stream normalizer and cross-provider message sanitizer (`REQ-PBT-04`).

  Normalizes raw Server-Sent Event (SSE) byte streams from:
  - `:anthropic` (`anthropic-messages`)
  - `:openai` (`openai-responses` / `openai-completions`)
  - `:google` (`google-generative-ai`)

  into a canonical sequence of events:
  - `{:start, %{model: String.t(), provider: atom()}}`
  - `{:text_delta, %{index: non_neg_integer(), delta: String.t()}}`
  - `{:thinking_delta, %{index: non_neg_integer(), delta: String.t(), signature: String.t() | nil}}`
  - `{:toolcall_delta, %{index: non_neg_integer(), id: String.t(), name: String.t(), raw_json_delta: String.t(), partial_args: map()}}`
  - `{:done, %{stop_reason: String.t(), content: list(map()), usage: map()}}`
  - `{:error, %{reason: term()}}`

  Guarantees chunk-boundary invariance (`REQ-PBT-04`): arbitrary byte-level chunk splitting of an
  SSE stream produces the exact same final `:done` message and accumulated tool-call arguments.
  """

  alias SuperPi.AI.Retry

  @buffer_bytes_max 4 * 1024 * 1024
  @stream_bytes_max 32 * 1024 * 1024
  @partial_json_bytes_max 8_192
  @json_nesting_depth_max 64

  @enforce_keys [:provider, :model]
  defstruct provider: :anthropic,
            model: "claude-sonnet-4-5",
            buffer: "",
            started?: false,
            blocks: %{},
            usage: %{"input_tokens" => 0, "output_tokens" => 0, "cache_read_tokens" => 0},
            stop_reason: "end_turn",
            data_lines: [],
            last_was_cr?: false,
            block_counter: 0,
            active_block_idx: nil,
            done?: false,
            stream_bytes: 0,
            limit_exceeded?: false

  @type t :: %__MODULE__{
          provider: :anthropic | :openai | :google,
          model: String.t(),
          buffer: String.t(),
          started?: boolean(),
          blocks: map(),
          usage: map(),
          stop_reason: String.t(),
          data_lines: list(String.t()),
          last_was_cr?: boolean(),
          block_counter: non_neg_integer(),
          active_block_idx: non_neg_integer() | nil,
          done?: boolean(),
          stream_bytes: non_neg_integer(),
          limit_exceeded?: boolean()
        }

  @doc """
  Initializes a new stream normalizer state for `provider` and `model`.
  """
  def new(provider \\ :anthropic, model \\ "claude-sonnet-4-5")
      when provider in [:anthropic, :openai, :google] and is_binary(model) do
    %__MODULE__{provider: provider, model: model}
  end

  @doc """
  Feeds an arbitrary binary chunk into the SSE normalizer and returns `{normalized_events, next_state}`.
  Handles arbitrary mid-line and mid-JSON chunk boundaries without losing state.
  """
  @spec feed_chunk(t(), binary()) :: {list(tuple()), t()}
  def feed_chunk(%__MODULE__{limit_exceeded?: true} = state, chunk) when is_binary(chunk) do
    {[], state}
  end

  def feed_chunk(%__MODULE__{} = state, chunk) when is_binary(chunk) do
    # If the previous chunk ended with \r, and this chunk starts with \n, drop that \n
    chunk =
      if state.last_was_cr? and String.starts_with?(chunk, "\n") do
        binary_part(chunk, 1, byte_size(chunk) - 1)
      else
        chunk
      end

    next_stream_bytes = state.stream_bytes + byte_size(chunk)

    if next_stream_bytes > stream_bytes_max() do
      {[{:error, %{reason: :stream_limit_exceeded, retryable: false}}],
       %__MODULE__{
         state
         | buffer: "",
           data_lines: [],
           stream_bytes: next_stream_bytes,
           limit_exceeded?: true
       }}
    else
      combined = state.buffer <> chunk
      {lines, remaining_buffer, last_was_cr?} = extract_lines(combined)

      if byte_size(remaining_buffer) > buffer_bytes_max() do
        {[{:error, %{reason: :stream_limit_exceeded, retryable: false}}],
         %__MODULE__{
           state
           | buffer: "",
             data_lines: [],
             stream_bytes: next_stream_bytes,
             limit_exceeded?: true
         }}
      else
        state = %__MODULE__{
          state
          | buffer: remaining_buffer,
            last_was_cr?: last_was_cr?,
            stream_bytes: next_stream_bytes
        }

        {events_rev, next_state} =
          Enum.reduce(lines, {[], state}, fn line, {acc_rev, st} ->
            {new_events, st2} = process_line(st, line)
            {Enum.reverse(new_events, acc_rev), st2}
          end)

        {Enum.reverse(events_rev), next_state}
      end
    end
  end

  defp buffer_bytes_max do
    SuperPi.Config.get(:stream_normalizer_buffer_bytes_max, @buffer_bytes_max)
  end

  defp stream_bytes_max do
    SuperPi.Config.get(:stream_normalizer_stream_bytes_max, @stream_bytes_max)
  end

  @doc """
  Flushes any remaining complete SSE data in the buffer and returns `{events, final_state}`.
  """
  @spec flush(t()) :: {list(tuple()), t()}
  def flush(%__MODULE__{limit_exceeded?: true} = state), do: {[], state}
  def flush(%__MODULE__{buffer: "", data_lines: []} = state), do: {[], state}

  def flush(%__MODULE__{} = state) do
    {lines, _rem, _cr} = extract_lines(state.buffer <> "\n")
    state = %__MODULE__{state | buffer: "", last_was_cr?: false}

    {line_events_rev, state} =
      Enum.reduce(lines, {[], state}, fn line, {acc_rev, st} ->
        {new_events, st2} = process_line(st, line)
        {Enum.reverse(new_events, acc_rev), st2}
      end)

    {dispatch_events, state} = dispatch_buffered_event(state)
    {Enum.reverse(line_events_rev) ++ dispatch_events, state}
  end

  @doc """
  Best-effort incremental JSON object parser for streaming `toolcall_delta` arguments.
  Automatically closes unclosed strings, arrays, and objects so callers can inspect `partial_args`
  before the tool call block finishes streaming.
  """
  @spec parse_partial_json(String.t()) :: map()
  def parse_partial_json(""), do: %{}

  def parse_partial_json(raw) when is_binary(raw) and byte_size(raw) > @partial_json_bytes_max,
    do: %{}

  def parse_partial_json(raw) when is_binary(raw) do
    trimmed = String.trim(raw)

    case JSON.decode(trimmed) do
      {:ok, map} when is_map(map) ->
        map

      _ ->
        repaired = repair_truncated_json(trimmed)

        case JSON.decode(repaired) do
          {:ok, map} when is_map(map) -> map
          _ -> %{}
        end
    end
  end

  @doc """
  Sanitizes conversation history messages when switching across LLM providers or models (`spec.md` §5):
  - Strips provider-proprietary `thinkingSignature` / `redacted_thinking` fields or downgrades
    unrecognized thinking blocks to plain text / omitted metadata when moving between providers
    (e.g. `:anthropic` -> `:openai` or `:google`).
  - Preserves `thinkingSignature` intact when the target `(provider, model)` matches the block's origin.
  """
  @spec sanitize_messages_for_target(list(map()), atom(), String.t()) :: list(map())
  def sanitize_messages_for_target(messages, target_provider, target_model)
      when is_list(messages) and is_atom(target_provider) and is_binary(target_model) do
    Enum.map(messages, &sanitize_message(&1, target_provider, target_model))
  end

  # --- Private Implementation ---

  defp sanitize_message(msg, target_provider, target_model) do
    msg_provider = Map.get(msg, "provider") || Map.get(msg, :provider)
    msg_model = Map.get(msg, "model") || Map.get(msg, :model)

    same_origin? =
      to_string(msg_provider) == to_string(target_provider) and msg_model == target_model

    sanitize_message_content(msg, Map.get(msg, "content"), same_origin?, target_provider)
  end

  defp sanitize_message_content(msg, blocks, same_origin?, target_provider)
       when is_list(blocks) do
    sanitized_blocks =
      blocks
      |> Enum.map(&sanitize_block(&1, same_origin?, target_provider))
      |> Enum.reject(&is_nil/1)

    msg
    |> Map.put("content", sanitized_blocks)
    |> Map.delete("thinkingSignature")
  end

  defp sanitize_message_content(msg, _other, true, _target_provider), do: msg

  defp sanitize_message_content(msg, _other, false, _target_provider) do
    Map.delete(msg, "thinkingSignature")
  end

  defp sanitize_block(%{"type" => "thinking"} = block, true = _same_origin?, _target_provider) do
    block
  end

  defp sanitize_block(%{"type" => "thinking"} = block, false = _same_origin?, target_provider) do
    thinking_text = Map.get(block, "thinking", "")

    case target_provider do
      :anthropic ->
        # Anthropic rejects foreign or unsigned thinking blocks; convert to plain text context
        if String.trim(thinking_text) == "" do
          nil
        else
          %{"type" => "text", "text" => "<thinking>\n#{thinking_text}\n</thinking>"}
        end

      _ ->
        # Strip proprietary cryptographic signature for OpenAI/Google
        block
        |> Map.delete("signature")
        |> Map.delete("thinkingSignature")
    end
  end

  defp sanitize_block(%{"type" => "redacted_thinking"} = block, true, _target_provider), do: block
  defp sanitize_block(%{"type" => "redacted_thinking"}, false, _target_provider), do: nil
  defp sanitize_block(other, _same_origin?, _target_provider), do: other

  defp extract_lines(binary) do
    do_extract_lines(binary, 0, 0, [], false)
  end

  defp do_extract_lines(binary, pos, line_start, lines_acc, last_was_cr?) do
    case :binary.match(binary, ["\r", "\n"], [{:scope, {pos, byte_size(binary) - pos}}]) do
      :nomatch ->
        rem_size = byte_size(binary) - line_start

        remaining =
          cond do
            rem_size == 0 -> ""
            line_start > 0 -> :binary.copy(binary_part(binary, line_start, rem_size))
            true -> binary
          end

        {Enum.reverse(lines_acc), remaining, last_was_cr?}

      {match_pos, 1} ->
        handle_line_break(binary, match_pos, line_start, lines_acc)
    end
  end

  defp handle_line_break(binary, match_pos, line_start, lines_acc) do
    line = binary_part(binary, line_start, match_pos - line_start)

    case :binary.at(binary, match_pos) do
      ?\n ->
        do_extract_lines(binary, match_pos + 1, match_pos + 1, [line | lines_acc], false)

      ?\r ->
        handle_cr_break(binary, match_pos, [line | lines_acc])
    end
  end

  defp handle_cr_break(binary, match_pos, lines_acc) do
    next_pos = match_pos + 1

    cond do
      next_pos >= byte_size(binary) ->
        {Enum.reverse(lines_acc), "", true}

      :binary.at(binary, next_pos) == ?\n ->
        do_extract_lines(binary, match_pos + 2, match_pos + 2, lines_acc, false)

      true ->
        do_extract_lines(binary, next_pos, next_pos, lines_acc, false)
    end
  end

  defp process_line(state, "") do
    dispatch_buffered_event(state)
  end

  defp process_line(state, ":" <> _) do
    {[], state}
  end

  defp process_line(state, "event:" <> _) do
    {[], state}
  end

  defp process_line(%__MODULE__{} = state, "data:" <> raw_payload) do
    payload =
      case raw_payload do
        " " <> rest -> rest
        other -> other
      end

    {[], %__MODULE__{state | data_lines: [payload | state.data_lines]}}
  end

  defp process_line(state, _other) do
    {[], state}
  end

  defp dispatch_buffered_event(%__MODULE__{data_lines: []} = state) do
    {[], state}
  end

  defp dispatch_buffered_event(%__MODULE__{data_lines: lines} = state) do
    payload = lines |> Enum.reverse() |> Enum.join("\n")
    state = %__MODULE__{state | data_lines: []}

    if payload == "[DONE]" do
      finalize_stream(state)
    else
      case JSON.decode(payload) do
        {:ok, decoded} when is_map(decoded) ->
          normalize_provider_event(state, decoded)

        {:ok, _non_map} ->
          {[], state}

        {:error, reason} ->
          {[{:error, %{reason: {:invalid_sse_json, reason, payload}}}], state}
      end
    end
  end

  defp normalize_provider_event(%__MODULE__{provider: :anthropic} = state, event) do
    {start_events, state} = ensure_started(state)
    normalize_anthropic_event(Map.get(event, "type"), event, state, start_events)
  end

  defp normalize_provider_event(%__MODULE__{provider: :openai} = state, event) do
    {start_events, state} = ensure_started(state)
    state = merge_optional_usage(state, Map.get(event, "usage"))
    dispatch_openai_event(event, state, start_events)
  end

  defp normalize_provider_event(%__MODULE__{provider: :google} = state, event) do
    {start_events, state} = ensure_started(state)
    dispatch_google_event(event, state, start_events)
  end

  # --- Anthropic Provider Normalization ---

  defp normalize_anthropic_event("message_start", event, %__MODULE__{} = state, start_events) do
    usage = event |> map_field("message") |> Map.get("usage")
    {start_events, merge_optional_usage(state, usage)}
  end

  defp normalize_anthropic_event(
         "content_block_start",
         %{"content_block" => cb} = event,
         %__MODULE__{} = state,
         start_events
       )
       when is_map(cb) do
    idx = int_field(event, "index", 0)
    block_state = init_block_from_anthropic(cb)
    {start_events, %__MODULE__{state | blocks: Map.put(state.blocks, idx, block_state)}}
  end

  defp normalize_anthropic_event("content_block_start", _event, state, start_events) do
    {start_events, state}
  end

  defp normalize_anthropic_event(
         "content_block_delta",
         event,
         %__MODULE__{} = state,
         start_events
       ) do
    idx = int_field(event, "index", 0)
    apply_anthropic_delta(state, start_events, idx, map_field(event, "delta"))
  end

  defp normalize_anthropic_event("message_delta", event, %__MODULE__{} = state, start_events) do
    stop_reason =
      case Map.get(event, "delta") do
        %{"stop_reason" => sr} when is_binary(sr) -> sr
        _ -> state.stop_reason
      end

    state = merge_optional_usage(state, Map.get(event, "usage"))
    {start_events, %__MODULE__{state | stop_reason: stop_reason}}
  end

  defp normalize_anthropic_event("message_stop", _event, state, start_events) do
    {done_events, final_state} = finalize_stream(state)
    {start_events ++ done_events, final_state}
  end

  defp normalize_anthropic_event("error", event, state, start_events) do
    err = Map.get(event, "error", %{"message" => "unknown_error"})
    {start_events ++ [error_event(err)], state}
  end

  defp normalize_anthropic_event(_other, _event, state, start_events) do
    {start_events, state}
  end

  # --- OpenAI Provider Normalization ---

  defp dispatch_openai_event(%{"type" => "error"} = event, state, start_events) do
    err = event["error"] || Map.take(event, ["code", "message", "param"])
    {start_events ++ [error_event(err)], state}
  end

  defp dispatch_openai_event(%{"error" => err}, state, start_events) when is_map(err) do
    {start_events ++ [error_event(err)], state}
  end

  defp dispatch_openai_event(%{"choices" => choices}, state, start_events)
       when is_list(choices) do
    handle_openai_choices(choices, state, start_events)
  end

  defp dispatch_openai_event(event, state, start_events) do
    dispatch_openai_response_event(Map.get(event, "type"), event, state, start_events)
  end

  defp handle_openai_choices([choice | _], state, start_events) when is_map(choice) do
    delta = map_field(choice, "delta")
    finish = Map.get(choice, "finish_reason")
    {delta_events, %__MODULE__{} = st} = apply_openai_choice_delta(state, delta)
    st = if is_binary(finish), do: %__MODULE__{st | stop_reason: finish}, else: st
    {start_events ++ delta_events, st}
  end

  defp handle_openai_choices(_choices, state, start_events) do
    {start_events, state}
  end

  defp dispatch_openai_response_event("response.incomplete", event, state, start_events) do
    handle_openai_response_incomplete(event, state, start_events)
  end

  defp dispatch_openai_response_event("response.failed", event, state, start_events) do
    handle_openai_response_error(event, state, start_events)
  end

  defp dispatch_openai_response_event("response.completed", event, state, start_events) do
    st = merge_optional_usage(state, event |> map_field("response") |> Map.get("usage"))
    {done_events, final_st} = finalize_stream(st)
    {start_events ++ done_events, final_st}
  end

  defp dispatch_openai_response_event("response.output_text.delta", event, state, start_events) do
    handle_openai_output_text_delta(event, state, start_events)
  end

  defp dispatch_openai_response_event("response.output_item.added", event, state, start_events) do
    handle_openai_output_item_added(event, state, start_events)
  end

  defp dispatch_openai_response_event("response.output_item.done", event, state, start_events) do
    handle_openai_output_item_done(event, state, start_events)
  end

  defp dispatch_openai_response_event(
         "response.function_call_arguments.delta",
         event,
         state,
         start_events
       ) do
    handle_openai_function_args_delta(event, state, start_events)
  end

  defp dispatch_openai_response_event(_other, _event, state, start_events) do
    {start_events, state}
  end

  defp handle_openai_response_incomplete(event, %__MODULE__{} = state, start_events) do
    resp = map_field(event, "response")

    if resp |> map_field("incomplete_details") |> Map.get("reason") == "max_output_tokens" do
      %__MODULE__{} = st = merge_optional_usage(state, Map.get(resp, "usage"))
      {done_events, final_st} = finalize_stream(%__MODULE__{st | stop_reason: "length"})
      {start_events ++ done_events, final_st}
    else
      handle_openai_response_error(event, state, start_events)
    end
  end

  defp handle_openai_response_error(event, state, start_events) do
    resp = map_field(event, "response")
    reason = Map.get(resp, "error") || Map.get(resp, "incomplete_details") || event

    {start_events ++ [error_event(reason)], state}
  end

  defp handle_openai_output_text_delta(event, %__MODULE__{} = state, start_events) do
    idx = int_field(event, "output_index", 0)
    key = {idx, int_field(event, "content_index", 0)}
    text = binary_field(event, "delta", "")
    block = Map.get(state.blocks, key, %{"type" => "text", "text" => ""})
    updated = Map.put(block, "text", binary_field(block, "text", "") <> text)
    st = %__MODULE__{state | blocks: Map.put(state.blocks, key, updated)}
    {start_events ++ [{:text_delta, %{index: idx, delta: text}}], st}
  end

  defp handle_openai_output_item_added(event, %__MODULE__{} = state, start_events) do
    item = map_field(event, "item")
    output_idx = int_field(event, "output_index", 0)
    key = {output_idx, 0}

    case Map.get(item, "type") do
      "function_call" ->
        block = %{
          "type" => "tool_call",
          "id" => binary_field(item, "call_id", "call_#{output_idx}"),
          "name" => binary_field(item, "name", ""),
          "raw_json" => "",
          "arguments" => %{}
        }

        {start_events, %__MODULE__{state | blocks: Map.put(state.blocks, key, block)}}

      _ ->
        {start_events, state}
    end
  end

  defp handle_openai_output_item_done(event, state, start_events) do
    item = map_field(event, "item")
    output_idx = int_field(event, "output_index", 0)
    key = {output_idx, 0}

    case Map.get(item, "type") do
      "function_call" ->
        finalize_openai_function_call_item(item, output_idx, key, state, start_events)

      "message" ->
        finalize_openai_message_item(item, output_idx, key, state, start_events)

      _ ->
        {start_events, state}
    end
  end

  defp finalize_openai_function_call_item(
         item,
         output_idx,
         key,
         %__MODULE__{} = state,
         start_events
       ) do
    existing = Map.get(state.blocks, key, %{})
    raw = binary_field(item, "arguments", binary_field(existing, "raw_json", ""))

    block = %{
      "type" => "tool_call",
      "id" => binary_field(item, "call_id", binary_field(existing, "id", "call_#{output_idx}")),
      "name" => binary_field(item, "name", binary_field(existing, "name", "")),
      "raw_json" => raw,
      "arguments" => parse_partial_json(raw)
    }

    {start_events, %__MODULE__{state | blocks: Map.put(state.blocks, key, block)}}
  end

  defp finalize_openai_message_item(item, output_idx, key, %__MODULE__{} = state, start_events) do
    text = extract_output_item_text(item)

    if Map.has_key?(state.blocks, key) or text == "" do
      {start_events, state}
    else
      block = %{"type" => "text", "text" => text}
      st = %__MODULE__{state | blocks: Map.put(state.blocks, key, block)}
      {start_events ++ [{:text_delta, %{index: output_idx, delta: text}}], st}
    end
  end

  defp extract_output_item_text(%{"content" => content}) when is_list(content) do
    content
    |> Enum.flat_map(fn
      %{"type" => "output_text", "text" => value} when is_binary(value) -> [value]
      _ -> []
    end)
    |> Enum.join("")
  end

  defp extract_output_item_text(_item), do: ""

  defp handle_openai_function_args_delta(event, %__MODULE__{} = state, start_events) do
    output_idx = int_field(event, "output_index", 0)
    key = {output_idx, 0}
    delta = binary_field(event, "delta", "")

    block =
      Map.get(state.blocks, key, %{
        "type" => "tool_call",
        "id" => "call_#{output_idx}",
        "name" => "",
        "raw_json" => "",
        "arguments" => %{}
      })

    new_raw = binary_field(block, "raw_json", "") <> delta
    partial = parse_partial_json(new_raw)
    updated = Map.merge(block, %{"raw_json" => new_raw, "arguments" => partial})

    ev =
      {:toolcall_delta,
       %{
         index: output_idx,
         id: updated["id"],
         name: updated["name"],
         raw_json_delta: delta,
         partial_args: partial
       }}

    {start_events ++ [ev], %__MODULE__{state | blocks: Map.put(state.blocks, key, updated)}}
  end

  # --- Google Provider Normalization ---

  defp dispatch_google_event(%{"error" => err}, state, start_events) when is_map(err) do
    {start_events ++ [error_event(err)], state}
  end

  defp dispatch_google_event(
         %{"promptFeedback" => %{"blockReason" => block_reason}},
         state,
         start_events
       )
       when not is_nil(block_reason) do
    {start_events ++ [{:error, %{reason: {:prompt_blocked, block_reason}}}], state}
  end

  defp dispatch_google_event(event, state, start_events) do
    state = merge_optional_usage(state, Map.get(event, "usageMetadata"))

    case Map.get(event, "candidates") do
      [cand | _] when is_map(cand) -> normalize_google_candidate(cand, state, start_events)
      _ -> {start_events, state}
    end
  end

  defp normalize_google_candidate(cand, state, start_events) do
    parts =
      case cand |> map_field("content") |> Map.get("parts") do
        list when is_list(list) -> list
        _ -> []
      end

    {part_events_rev, %__MODULE__{} = st} = Enum.reduce(parts, {[], state}, &apply_google_part/2)
    part_events = Enum.reverse(part_events_rev)
    maybe_finalize_google_candidate(Map.get(cand, "finishReason"), start_events, part_events, st)
  end

  defp maybe_finalize_google_candidate(finish, start_events, part_events, %__MODULE__{} = st)
       when finish in ["STOP", "MAX_TOKENS"] do
    {done_events, final_st} =
      finalize_stream(%__MODULE__{st | stop_reason: String.downcase(finish)})

    {start_events ++ part_events ++ done_events, final_st}
  end

  defp maybe_finalize_google_candidate(_finish, start_events, part_events, st) do
    {start_events ++ part_events, st}
  end

  defp apply_google_part(%{"thought" => true} = part, {ev_acc, %__MODULE__{} = s_acc}) do
    apply_google_thinking_part(part, ev_acc, s_acc)
  end

  defp apply_google_part(%{"text" => text} = part, {ev_acc, %__MODULE__{} = s_acc})
       when is_binary(text) do
    apply_google_text_part(part, text, ev_acc, s_acc)
  end

  defp apply_google_part(%{"functionCall" => fc} = part, {ev_acc, %__MODULE__{} = s_acc})
       when is_map(fc) do
    apply_google_function_call_part(part, fc, ev_acc, s_acc)
  end

  defp apply_google_part(_other, acc), do: acc

  defp apply_google_thinking_part(part, ev_acc, %__MODULE__{} = s_acc) do
    text = binary_field(part, "text", "")
    sig = binary_field(part, "thoughtSignature", nil)

    if active_block_type?(s_acc, "thinking") do
      idx = s_acc.active_block_idx
      block = s_acc.blocks[idx]

      updated = %{
        block
        | "thinking" => binary_field(block, "thinking", "") <> text,
          "signature" => sig || block["signature"]
      }

      s_next = %__MODULE__{s_acc | blocks: Map.put(s_acc.blocks, idx, updated)}

      {[{:thinking_delta, %{index: idx, delta: text, signature: updated["signature"]}} | ev_acc],
       s_next}
    else
      block = %{"type" => "thinking", "thinking" => text, "signature" => sig}
      {idx, s_next} = append_google_block(s_acc, block)
      {[{:thinking_delta, %{index: idx, delta: text, signature: sig}} | ev_acc], s_next}
    end
  end

  defp apply_google_text_part(part, text, ev_acc, %__MODULE__{} = s_acc) do
    sig = binary_field(part, "thoughtSignature", nil)

    if active_block_type?(s_acc, "text") do
      idx = s_acc.active_block_idx
      block = s_acc.blocks[idx]

      updated =
        %{block | "text" => binary_field(block, "text", "") <> text}
        |> maybe_put_thought_signature(sig)

      s_next = %__MODULE__{s_acc | blocks: Map.put(s_acc.blocks, idx, updated)}
      {[{:text_delta, %{index: idx, delta: text}} | ev_acc], s_next}
    else
      block = maybe_put_thought_signature(%{"type" => "text", "text" => text}, sig)
      {idx, s_next} = append_google_block(s_acc, block)
      {[{:text_delta, %{index: idx, delta: text}} | ev_acc], s_next}
    end
  end

  defp apply_google_function_call_part(part, fc, ev_acc, %__MODULE__{} = s_acc) do
    name = binary_field(fc, "name", "tool")
    tool_count = Enum.count(s_acc.blocks, fn {_k, b} -> b["type"] == "tool_call" end) + 1
    id = binary_field(fc, "id", "fc_#{tool_count}")
    args = map_field(fc, "args")
    sig = binary_field(part, "thoughtSignature", binary_field(fc, "thoughtSignature", nil))
    raw_json = JSON.encode!(args)

    block =
      %{
        "type" => "tool_call",
        "id" => id,
        "name" => name,
        "raw_json" => raw_json,
        "arguments" => args
      }
      |> maybe_put_thought_signature(sig)

    {idx, s_next} = append_google_block(s_acc, block)

    ev =
      {:toolcall_delta,
       %{index: idx, id: id, name: name, raw_json_delta: raw_json, partial_args: args}}

    {[ev | ev_acc], s_next}
  end

  defp active_block_type?(%__MODULE__{active_block_idx: nil}, _type), do: false

  defp active_block_type?(%__MODULE__{active_block_idx: idx, blocks: blocks}, type) do
    get_in(blocks, [idx, "type"]) == type
  end

  defp append_google_block(%__MODULE__{} = s_acc, block) do
    idx = s_acc.block_counter

    s_next = %__MODULE__{
      s_acc
      | blocks: Map.put(s_acc.blocks, idx, block),
        block_counter: idx + 1,
        active_block_idx: idx
    }

    {idx, s_next}
  end

  defp maybe_put_thought_signature(block, nil), do: block
  defp maybe_put_thought_signature(block, sig), do: Map.put(block, "thoughtSignature", sig)

  defp merge_optional_usage(%__MODULE__{} = state, usage) when is_map(usage) do
    %__MODULE__{state | usage: merge_usage(state.usage, usage)}
  end

  defp merge_optional_usage(%__MODULE__{} = state, _other), do: state

  defp error_event(err) do
    {:error, %{reason: err, retryable: retryable_error?(err)}}
  end

  defp ensure_started(%__MODULE__{started?: true} = state), do: {[], state}

  defp ensure_started(%__MODULE__{started?: false} = state) do
    {[{:start, %{provider: state.provider, model: state.model}}],
     %__MODULE__{state | started?: true}}
  end

  defp init_block_from_anthropic(%{"type" => "thinking"}) do
    %{"type" => "thinking", "thinking" => "", "signature" => nil}
  end

  defp init_block_from_anthropic(%{"type" => "tool_use", "id" => id, "name" => name})
       when is_binary(id) and is_binary(name) do
    %{"type" => "tool_call", "id" => id, "name" => name, "raw_json" => "", "arguments" => %{}}
  end

  defp init_block_from_anthropic(%{"type" => "redacted_thinking", "data" => _data} = cb) do
    cb
  end

  defp init_block_from_anthropic(%{"type" => "text"}) do
    %{"type" => "text", "text" => ""}
  end

  defp init_block_from_anthropic(other) when is_map(other) do
    other
  end

  defp apply_anthropic_delta(%__MODULE__{} = state, start_events, idx, %{
         "type" => "text_delta",
         "text" => chunk
       })
       when is_binary(chunk) do
    block = Map.get(state.blocks, idx, %{"type" => "text", "text" => ""})
    updated = Map.put(block, "text", binary_field(block, "text", "") <> chunk)
    next_state = %__MODULE__{state | blocks: Map.put(state.blocks, idx, updated)}
    {start_events ++ [{:text_delta, %{index: idx, delta: chunk}}], next_state}
  end

  defp apply_anthropic_delta(%__MODULE__{} = state, start_events, idx, %{
         "type" => "thinking_delta",
         "thinking" => chunk
       })
       when is_binary(chunk) do
    block =
      Map.get(state.blocks, idx, %{"type" => "thinking", "thinking" => "", "signature" => nil})

    updated = Map.put(block, "thinking", binary_field(block, "thinking", "") <> chunk)
    next_state = %__MODULE__{state | blocks: Map.put(state.blocks, idx, updated)}

    {start_events ++
       [{:thinking_delta, %{index: idx, delta: chunk, signature: updated["signature"]}}],
     next_state}
  end

  defp apply_anthropic_delta(%__MODULE__{} = state, start_events, idx, %{
         "type" => "signature_delta",
         "signature" => sig_chunk
       })
       when is_binary(sig_chunk) do
    block =
      Map.get(state.blocks, idx, %{"type" => "thinking", "thinking" => "", "signature" => ""})

    prev_sig = binary_field(block, "signature", "")
    updated = Map.put(block, "signature", prev_sig <> sig_chunk)
    next_state = %__MODULE__{state | blocks: Map.put(state.blocks, idx, updated)}

    {start_events ++
       [{:thinking_delta, %{index: idx, delta: "", signature: updated["signature"]}}], next_state}
  end

  defp apply_anthropic_delta(%__MODULE__{} = state, start_events, idx, %{
         "type" => "input_json_delta",
         "partial_json" => json_chunk
       })
       when is_binary(json_chunk) do
    block =
      Map.get(state.blocks, idx, %{
        "type" => "tool_call",
        "id" => "tool_#{idx}",
        "name" => "unknown",
        "raw_json" => "",
        "arguments" => %{}
      })

    new_raw = binary_field(block, "raw_json", "") <> json_chunk
    partial = parse_partial_json(new_raw)

    updated = %{
      "type" => "tool_call",
      "id" => block["id"],
      "name" => block["name"],
      "raw_json" => new_raw,
      "arguments" => partial
    }

    next_state = %__MODULE__{state | blocks: Map.put(state.blocks, idx, updated)}

    ev =
      {:toolcall_delta,
       %{
         index: idx,
         id: updated["id"],
         name: updated["name"],
         raw_json_delta: json_chunk,
         partial_args: partial
       }}

    {start_events ++ [ev], next_state}
  end

  defp apply_anthropic_delta(%__MODULE__{} = state, start_events, _idx, _unknown_delta),
    do: {start_events, state}

  defp apply_openai_choice_delta(%__MODULE__{} = state, delta) when is_map(delta) do
    {events, state} = apply_openai_content_delta(state, Map.get(delta, "content"))
    apply_openai_tool_calls_delta(state, events, Map.get(delta, "tool_calls"))
  end

  defp apply_openai_choice_delta(%__MODULE__{} = state, _other), do: {[], state}

  defp apply_openai_content_delta(%__MODULE__{} = state, text)
       when is_binary(text) and text != "" do
    block = Map.get(state.blocks, 0, %{"type" => "text", "text" => ""})
    updated = Map.put(block, "text", binary_field(block, "text", "") <> text)

    {[{:text_delta, %{index: 0, delta: text}}],
     %__MODULE__{state | blocks: Map.put(state.blocks, 0, updated)}}
  end

  defp apply_openai_content_delta(state, _other), do: {[], state}

  defp apply_openai_tool_calls_delta(state, events, tc_list) when is_list(tc_list) do
    {ev_rev, next_state} =
      Enum.reduce(tc_list, {Enum.reverse(events), state}, &apply_openai_tool_call/2)

    {Enum.reverse(ev_rev), next_state}
  end

  defp apply_openai_tool_calls_delta(state, events, _other), do: {events, state}

  defp apply_openai_tool_call(tc, {ev_acc, %__MODULE__{} = st_acc}) when is_map(tc) do
    idx = int_field(tc, "index", 0) + 1

    existing =
      Map.get(st_acc.blocks, idx, %{
        "type" => "tool_call",
        "id" => "call_#{idx}",
        "name" => "",
        "raw_json" => "",
        "arguments" => %{}
      })

    id = binary_field(tc, "id", existing["id"])
    fn_map = map_field(tc, "function")
    name = binary_field(fn_map, "name", existing["name"])
    arg_chunk = binary_field(fn_map, "arguments", "")
    new_raw = binary_field(existing, "raw_json", "") <> arg_chunk
    partial = parse_partial_json(new_raw)

    updated = %{
      "type" => "tool_call",
      "id" => id,
      "name" => name,
      "raw_json" => new_raw,
      "arguments" => partial
    }

    ev =
      {:toolcall_delta,
       %{index: idx, id: id, name: name, raw_json_delta: arg_chunk, partial_args: partial}}

    {[ev | ev_acc], %__MODULE__{st_acc | blocks: Map.put(st_acc.blocks, idx, updated)}}
  end

  defp apply_openai_tool_call(_other, acc), do: acc

  defp map_field(map, key) when is_map(map) do
    case Map.get(map, key) do
      val when is_map(val) -> val
      _ -> %{}
    end
  end

  defp int_field(map, key, default) when is_map(map) do
    case Map.get(map, key) do
      val when is_integer(val) -> val
      _ -> default
    end
  end

  defp binary_field(map, key, default) when is_map(map) do
    case Map.get(map, key) do
      val when is_binary(val) -> val
      _ -> default
    end
  end

  defp finalize_stream(%__MODULE__{done?: true} = state), do: {[], state}

  defp finalize_stream(%__MODULE__{} = state) do
    ordered_content =
      state.blocks
      |> Enum.sort_by(fn {idx, _} -> idx end)
      |> Enum.map(fn {_idx, block} -> finalize_content_block(block) end)

    case for({:invalid, id} <- ordered_content, do: id) do
      [] ->
        finalize_valid(state, ordered_content)

      ids ->
        {[{:error, %{reason: {:invalid_tool_arguments, ids}, retryable: true}}],
         %__MODULE__{state | done?: true}}
    end
  end

  defp finalize_content_block(%{"type" => "tool_call", "raw_json" => raw} = tc) do
    # Partial JSON is for UI deltas only. A tool runs only with arguments that parse.
    case strict_arguments(raw) do
      {:ok, args} -> tc |> Map.put("arguments", args) |> Map.delete("raw_json")
      :error -> {:invalid, tc["id"]}
    end
  end

  defp finalize_content_block(other), do: other

  defp strict_arguments(raw) do
    if String.trim(raw) == "" do
      {:ok, %{}}
    else
      case JSON.decode(raw) do
        {:ok, decoded} when is_map(decoded) -> {:ok, decoded}
        _ -> :error
      end
    end
  end

  # Overload, rate limit and internal errors pass; the request can be sent again. Gemini names an
  # error by gRPC `status` and by HTTP `code`, the other APIs by `type` or a string `code`.
  @retryable_errors ~w(overloaded_error rate_limit_error api_error server_error rate_limit_exceeded)
  @retryable_grpc ~w(UNAVAILABLE RESOURCE_EXHAUSTED DEADLINE_EXCEEDED INTERNAL ABORTED)

  defp retryable_error?(%{} = err) do
    err["type"] in @retryable_errors or err["code"] in @retryable_errors or
      err["status"] in @retryable_grpc or Retry.retryable_status?(err["code"])
  end

  defp retryable_error?(_), do: false

  defp finalize_valid(%__MODULE__{} = state, ordered_content) do
    done_event =
      {:done,
       %{
         stop_reason: state.stop_reason,
         content: ordered_content,
         usage: state.usage
       }}

    {[done_event], %__MODULE__{state | done?: true}}
  end

  defp merge_usage(prev, incoming) when is_map(incoming) do
    prev = prev || %{}

    %{
      "input_tokens" =>
        first_truthy(
          incoming,
          ["promptTokenCount", "prompt_tokens", "input_tokens"],
          Map.get(prev, "input_tokens", 0)
        ),
      "output_tokens" =>
        first_truthy(
          incoming,
          ["candidatesTokenCount", "completion_tokens", "output_tokens"],
          Map.get(prev, "output_tokens", 0)
        ),
      "cache_read_tokens" =>
        first_truthy(
          incoming,
          ["cachedContentTokenCount", "cache_read_input_tokens", "cache_read_tokens"],
          Map.get(prev, "cache_read_tokens", 0)
        )
    }
  end

  defp first_truthy(map, keys, default) do
    Enum.find_value(keys, default, &Map.get(map, &1))
  end

  # Repairs truncated JSON strings/objects so partial tool arguments can be inspected live
  defp repair_truncated_json(str) do
    case fast_scan_json(str) do
      :depth_exceeded ->
        ""

      {in_string?, escaped?, stack} ->
        base =
          cond do
            escaped? ->
              binary_part(str, 0, byte_size(str) - 1)

            in_string? ->
              strip_truncated_u(str)

            true ->
              str
          end

        base = if in_string?, do: base <> "\"", else: base
        base = strip_trailing_delimiters(base)

        closed =
          if ends_with_open_key?(base) do
            base <> ": null"
          else
            base
          end

        closed <> Enum.join(stack, "")
    end
  end

  defp strip_truncated_u(str) do
    tail_len = min(byte_size(str), 6)
    prefix_len = byte_size(str) - tail_len
    tail = binary_part(str, prefix_len, tail_len)
    new_tail = Regex.replace(~r/\\u[0-9a-fA-F]{0,3}$/, tail, "")
    binary_part(str, 0, prefix_len) <> new_tail
  end

  defp strip_trailing_delimiters(str) do
    tail_len = min(byte_size(str), 16)
    prefix_len = byte_size(str) - tail_len
    tail = binary_part(str, prefix_len, tail_len)
    new_tail = Regex.replace(~r/[,:\s]+$/, tail, "")
    binary_part(str, 0, prefix_len) <> new_tail
  end

  defp ends_with_open_key?(str) do
    tail_len = min(byte_size(str), 64)
    prefix_len = byte_size(str) - tail_len
    tail = binary_part(str, prefix_len, tail_len)
    Regex.match?(~r/\{\s*"[^"]+"\s*$/, tail) or Regex.match?(~r/,\s*"[^"]+"\s*$/, tail)
  end

  defp fast_scan_json(binary) do
    do_fast_scan(binary, false, [], 0)
  end

  defp do_fast_scan(binary, true = _in_str, stack, depth) do
    case :binary.match(binary, ["\"", "\\"]) do
      :nomatch -> {true, false, stack}
      {pos, 1} -> scan_in_string_match(binary, pos, stack, depth)
    end
  end

  defp do_fast_scan(binary, false = _in_str, stack, depth) do
    case :binary.match(binary, ["\"", "{", "}", "[", "]"]) do
      :nomatch -> {false, false, stack}
      {pos, 1} -> scan_outside_string_match(binary, pos, stack, depth)
    end
  end

  defp scan_in_string_match(binary, pos, stack, depth) do
    rest = binary_part(binary, pos + 1, byte_size(binary) - pos - 1)
    scan_in_string_char(:binary.at(binary, pos), rest, stack, depth)
  end

  defp scan_in_string_char(?", rest, stack, depth), do: do_fast_scan(rest, false, stack, depth)
  defp scan_in_string_char(?\\, <<>>, stack, _depth), do: {true, true, stack}

  defp scan_in_string_char(?\\, <<_esc::8, after_esc::binary>>, stack, depth) do
    do_fast_scan(after_esc, true, stack, depth)
  end

  defp scan_outside_string_match(binary, pos, stack, depth) do
    rest = binary_part(binary, pos + 1, byte_size(binary) - pos - 1)
    scan_outside_string_char(:binary.at(binary, pos), rest, stack, depth)
  end

  defp scan_outside_string_char(?", rest, stack, depth), do: do_fast_scan(rest, true, stack, depth)

  defp scan_outside_string_char(?{, _rest, _stack, depth) when depth >= @json_nesting_depth_max,
    do: :depth_exceeded

  defp scan_outside_string_char(?[, _rest, _stack, depth) when depth >= @json_nesting_depth_max,
    do: :depth_exceeded

  defp scan_outside_string_char(?{, rest, stack, depth),
    do: do_fast_scan(rest, false, ["}" | stack], depth + 1)

  defp scan_outside_string_char(?[, rest, stack, depth),
    do: do_fast_scan(rest, false, ["]" | stack], depth + 1)

  defp scan_outside_string_char(?}, rest, stack, depth) do
    {next_stack, next_depth} = pop_stack(stack, "}", depth)
    do_fast_scan(rest, false, next_stack, next_depth)
  end

  defp scan_outside_string_char(?], rest, stack, depth) do
    {next_stack, next_depth} = pop_stack(stack, "]", depth)
    do_fast_scan(rest, false, next_stack, next_depth)
  end

  defp pop_stack([expected | rest], expected, depth), do: {rest, max(depth - 1, 0)}
  defp pop_stack(stack, _expected, depth), do: {stack, depth}
end
