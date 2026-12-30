defmodule SuperPi.AI.StreamNormalizerTest do
  use SuperPi.DataCase, async: false

  use ExUnitProperties

  alias SuperPi.AI.StreamNormalizer

  alias SuperPi.AI.VirtualModel

  alias SuperPi.Durable.Storage

  describe "Property-Based Tests: SSE Stream Chunk-Boundary Invariance & Cross-Provider Sanitization (REQ-PBT-04)" do
    property "arbitrary byte-chunk splitting of an Anthropic SSE stream yields identical :done content and tool arguments" do
      check all(
              text_part <- string(:alphanumeric, min_length: 3, max_length: 40),
              thinking_part <- string(:alphanumeric, min_length: 3, max_length: 40),
              sig_part <- string(:alphanumeric, min_length: 8, max_length: 24),
              tool_name <- member_of(["read", "write", "edit", "bash", "grep"]),
              file_path <- string(:alphanumeric, min_length: 4, max_length: 20),
              line_limit <- integer(1..500),
              chunk_sizes <- list_of(integer(1..37), min_length: 5, max_length: 40),
              max_runs: 50
            ) do
        tool_args = %{"path" => "/tmp/#{file_path}.ex", "limit" => line_limit}
        tool_json = Jason.encode!(tool_args)

        # Split tool_json into 3 pieces to simulate partial JSON deltas inside SSE events
        mid1 = div(byte_size(tool_json), 3)
        mid2 = div(byte_size(tool_json) * 2, 3)
        json_p1 = binary_part(tool_json, 0, mid1)
        json_p2 = binary_part(tool_json, mid1, mid2 - mid1)
        json_p3 = binary_part(tool_json, mid2, byte_size(tool_json) - mid2)

        sse_stream =
          [
            ~s(event: message_start\ndata: {"type":"message_start","message":{"usage":{"input_tokens":120,"cache_read_input_tokens":80}}}\n\n),
            ~s(event: content_block_start\ndata: {"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":""}}\n\n),
            ~s(event: content_block_delta\ndata: {"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":#{Jason.encode!(thinking_part)}}}\n\n),
            ~s(event: content_block_delta\ndata: {"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":#{Jason.encode!(sig_part)}}}\n\n),
            ~s(event: content_block_start\ndata: {"type":"content_block_start","index":1,"content_block":{"type":"text","text":""}}\n\n),
            ~s(event: content_block_delta\ndata: {"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":#{Jason.encode!(text_part)}}}\n\n),
            ~s(event: content_block_start\ndata: {"type":"content_block_start","index":2,"content_block":{"type":"tool_use","id":"toolu_01","name":#{Jason.encode!(tool_name)}}}\n\n),
            ~s(event: content_block_delta\ndata: {"type":"content_block_delta","index":2,"delta":{"type":"input_json_delta","partial_json":#{Jason.encode!(json_p1)}}}\n\n),
            ~s(event: content_block_delta\ndata: {"type":"content_block_delta","index":2,"delta":{"type":"input_json_delta","partial_json":#{Jason.encode!(json_p2)}}}\n\n),
            ~s(event: content_block_delta\ndata: {"type":"content_block_delta","index":2,"delta":{"type":"input_json_delta","partial_json":#{Jason.encode!(json_p3)}}}\n\n),
            ~s(event: message_delta\ndata: {"type":"message_delta","delta":{"stop_reason":"tool_use"},"usage":{"output_tokens":45}}\n\n),
            ~s(event: message_stop\ndata: {"type":"message_stop"}\n\n)
          ]
          |> Enum.join("")

        # Reference single-shot feed
        {ref_events, ref_state} =
          StreamNormalizer.feed_chunk(
            StreamNormalizer.new(:anthropic, "claude-sonnet-4-5"),
            sse_stream
          )

        {ref_flush, _} = StreamNormalizer.flush(ref_state)
        all_ref = ref_events ++ ref_flush

        # Arbitrary byte-chunked feed
        chunks = split_binary_by_sizes(sse_stream, chunk_sizes)

        {chunked_events, final_state} =
          Enum.reduce(chunks, {[], StreamNormalizer.new(:anthropic, "claude-sonnet-4-5")}, fn ch,
                                                                                              {ev_acc,
                                                                                               st} ->
            {evs, st2} = StreamNormalizer.feed_chunk(st, ch)
            {ev_acc ++ evs, st2}
          end)

        {flush_events, _} = StreamNormalizer.flush(final_state)
        all_chunked = chunked_events ++ flush_events

        assert all_chunked == all_ref

        {:done, done_payload} = List.last(all_chunked)
        assert done_payload.stop_reason == "tool_use"

        assert done_payload.usage == %{
                 "input_tokens" => 120,
                 "output_tokens" => 45,
                 "cache_read_tokens" => 80
               }

        [thinking_block, text_block, tool_block] = done_payload.content

        assert thinking_block == %{
                 "type" => "thinking",
                 "thinking" => thinking_part,
                 "signature" => sig_part
               }

        assert text_block == %{"type" => "text", "text" => text_part}

        assert tool_block == %{
                 "type" => "tool_call",
                 "id" => "toolu_01",
                 "name" => tool_name,
                 "arguments" => tool_args
               }
      end
    end

    property "parse_partial_json never raises on arbitrary prefixes of valid JSON objects and returns a map" do
      check all(
              key1 <- string(:alphanumeric, min_length: 1, max_length: 12),
              val1 <- string(:alphanumeric, min_length: 1, max_length: 25),
              key2 <- string(:alphanumeric, min_length: 1, max_length: 12),
              val2 <- integer(1..10_000),
              cut_pos <- integer(1..100),
              max_runs: 50
            ) do
        full_json = Jason.encode!(%{key1 => val1, key2 => val2})
        prefix_len = min(cut_pos, byte_size(full_json))
        prefix = binary_part(full_json, 0, prefix_len)

        parsed = StreamNormalizer.parse_partial_json(prefix)
        assert is_map(parsed)

        # Full JSON always decodes to exact map
        assert StreamNormalizer.parse_partial_json(full_json) == %{key1 => val1, key2 => val2}
      end
    end

    property "cross-provider sanitization strips cryptographic thinkingSignature on provider switch and preserves it on same origin" do
      check all(
              origin_provider <- member_of([:anthropic, :openai, :google]),
              target_provider <- member_of([:anthropic, :openai, :google]),
              thought_text <- string(:alphanumeric, min_length: 4, max_length: 30),
              signature <- string(:alphanumeric, min_length: 10, max_length: 30),
              reply_text <- string(:alphanumeric, min_length: 4, max_length: 30),
              max_runs: 50
            ) do
        origin_model = "model-#{origin_provider}"

        target_model =
          if origin_provider == target_provider,
            do: origin_model,
            else: "model-#{target_provider}"

        messages = [
          %{
            "role" => "assistant",
            "provider" => to_string(origin_provider),
            "model" => origin_model,
            "thinkingSignature" => signature,
            "content" => [
              %{
                "type" => "thinking",
                "thinking" => thought_text,
                "signature" => signature,
                "thinkingSignature" => signature
              },
              %{"type" => "redacted_thinking", "data" => "encrypted_blob"},
              %{"type" => "text", "text" => reply_text}
            ]
          }
        ]

        [sanitized] =
          StreamNormalizer.sanitize_messages_for_target(messages, target_provider, target_model)

        if origin_provider == target_provider do
          assert Enum.any?(
                   sanitized["content"],
                   &(&1["type"] == "thinking" and &1["signature"] == signature)
                 )

          assert Enum.any?(sanitized["content"], &(&1["type"] == "redacted_thinking"))
        else
          refute Map.has_key?(sanitized, "thinkingSignature")
          refute Enum.any?(sanitized["content"], &(&1["type"] == "redacted_thinking"))

          Enum.each(sanitized["content"], fn block ->
            refute Map.has_key?(block, "signature")
            refute Map.has_key?(block, "thinkingSignature")
          end)
        end
      end
    end

    test "VirtualModel resolves virtual aliases and maintains UUIDv7 session affinity across turns and forks" do
      resolved = VirtualModel.resolve("coding")
      assert resolved.provider == :anthropic
      assert resolved.model == "claude-sonnet-4-5"
      assert resolved.thinking_budget == 8_192

      fallback = VirtualModel.resolve("coding", fallback: true)
      assert fallback.provider == :openai
      assert fallback.model == "gpt-5"

      conv = Storage.create_conversation!()
      p1 = VirtualModel.ensure_provider_session!(conv.id, :anthropic, "claude-sonnet-4-5")
      p2 = VirtualModel.ensure_provider_session!(conv.id, :anthropic, "claude-sonnet-4-5")
      assert p1["sessionId"] == p2["sessionId"]

      e1 = Storage.append_entry!(conv.id, "pi.message", %{"role" => "user", "content" => "hi"})
      fork_conv = Storage.fork_conversation!(conv.id, e1.id)

      fork_p =
        VirtualModel.ensure_provider_session!(fork_conv.id, :anthropic, "claude-sonnet-4-5")

      assert fork_p["sessionId"] != p1["sessionId"]
    end

    test "Google Gemini SSE stream normalizer extracts usageMetadata and populates usage tokens in :done payload" do
      sse_stream =
        ~s(data: {"candidates":[{"content":{"parts":[{"text":"Hello world"}]},"finishReason":"STOP"}],"usageMetadata":{"promptTokenCount":1250,"candidatesTokenCount":45,"totalTokenCount":1295}}\n\n)

      normalizer = StreamNormalizer.new(:google, "gemini-3-flash-preview")
      {events, st} = StreamNormalizer.feed_chunk(normalizer, sse_stream)
      {flush_events, _} = StreamNormalizer.flush(st)
      all_events = events ++ flush_events

      done_payload =
        Enum.find_value(all_events, fn
          {:done, payload} -> payload
          _ -> nil
        end)

      assert done_payload != nil
      assert done_payload.usage["input_tokens"] == 1250
      assert done_payload.usage["output_tokens"] == 45
    end

    test "OpenAI SSE stream normalizer extracts usage and populates usage tokens in :done payload" do
      sse_stream =
        [
          ~s(data: {"choices":[{"index":0,"delta":{"content":"Hi"}}]}\n\n),
          ~s(data: {"choices":[{"index":0,"delta":{},"finish_reason":"stop"}],"usage":{"prompt_tokens":520,"completion_tokens":12,"total_tokens":532}}\n\n),
          ~s(data: [DONE]\n\n)
        ]
        |> Enum.join("")

      normalizer = StreamNormalizer.new(:openai, "gpt-4o")
      {events, st} = StreamNormalizer.feed_chunk(normalizer, sse_stream)
      {flush_events, _} = StreamNormalizer.flush(st)
      all_events = events ++ flush_events

      done_payload =
        Enum.find_value(all_events, fn
          {:done, payload} -> payload
          _ -> nil
        end)

      assert done_payload != nil
      assert done_payload.usage["input_tokens"] == 520
      assert done_payload.usage["output_tokens"] == 12
    end
  end

  defp split_binary_by_sizes(<<>>, _sizes), do: []

  defp split_binary_by_sizes(bin, [sz | rest]) do
    take = min(sz, byte_size(bin))
    <<chunk::binary-size(^take), rem_bin::binary>> = bin
    [chunk | split_binary_by_sizes(rem_bin, rest ++ [sz])]
  end

  defp run(provider, chunks) when is_list(chunks) do
    {events, st} =
      Enum.reduce(chunks, {[], StreamNormalizer.new(provider, "m")}, fn chunk, {acc, st} ->
        {evs, st2} = StreamNormalizer.feed_chunk(st, chunk)
        {acc ++ evs, st2}
      end)

    {flush, _} = StreamNormalizer.flush(st)
    events ++ flush
  end

  defp tool_argument_chunks(size) do
    json = Jason.encode!(%{"content" => String.duplicate("a", size)})
    whole = div(byte_size(json), 50) * 50
    deltas = for <<piece::binary-size(50) <- binary_part(json, 0, whole)>>, do: piece
    rest = binary_part(json, whole, byte_size(json) - whole)

    start_ev =
      sse(%{
        "type" => "content_block_start",
        "index" => 0,
        "content_block" => %{"type" => "tool_use", "id" => "t", "name" => "write"}
      })

    [start_ev] ++
      Enum.map(deltas ++ [rest], fn d ->
        sse(%{
          "type" => "content_block_delta",
          "index" => 0,
          "delta" => %{"type" => "input_json_delta", "partial_json" => d}
        })
      end)
  end

  # Counts events instead of collecting them, so the helper adds no cost of its own that grows
  # with the stream.
  defp feed_counting(chunks) do
    {count, st} =
      Enum.reduce(chunks, {0, StreamNormalizer.new(:anthropic, "m")}, fn chunk, {n, st} ->
        {evs, st2} = StreamNormalizer.feed_chunk(st, chunk)
        {n + length(evs), st2}
      end)

    {flush, _} = StreamNormalizer.flush(st)
    count + length(flush)
  end

  defp best_of(runs, fun) do
    1..runs |> Enum.map(fn _ -> elem(:timer.tc(fun), 0) end) |> Enum.min()
  end

  defp done(events),
    do:
      Enum.find_value(events, fn
        {:done, d} -> d
        _ -> nil
      end)

  defp sse(map), do: "data: " <> Jason.encode!(map) <> "\n\n"

  defp gemini(parts, extra \\ %{}) do
    sse(Map.merge(%{"candidates" => [%{"content" => %{"parts" => parts}}]}, extra))
  end

  defp types(done), do: Enum.map(done.content, & &1["type"])

  defp safe(fun) do
    {:ok, fun.()}
  rescue
    e -> {:raised, e}
  end

  describe "non-object JSON data lines" do
    for provider <- [:anthropic, :openai, :google],
        {label, payload} <- [
          array: "[1,2]",
          string: ~s("hello"),
          number: "42",
          null: "null",
          bool: "true"
        ] do
      test "#{provider}: #{label} payload does not raise" do
        result =
          try do
            {:ok, run(unquote(provider), ["data: #{unquote(payload)}\n\n"])}
          rescue
            e -> {:raised, e}
          end

        assert {:ok, events} = result, "feed_chunk raised: #{inspect(result)}"
        assert is_list(events)
      end
    end
  end

  describe "Google block order" do
    test "final content keeps arrival order thinking, text, tool_call" do
      stream =
        gemini(
          [
            %{"thought" => true, "text" => "T"},
            %{"text" => "X"},
            %{"functionCall" => %{"name" => "read", "args" => %{"path" => "a"}}}
          ],
          %{}
        )

      d = run(:google, [stream, "data: [DONE]\n\n"]) |> done()
      assert types(d) == ["thinking", "text", "tool_call"], "got #{inspect(types(d))}"
    end

    test "a tool call that arrives before later text keeps its position" do
      stream =
        gemini([
          %{"text" => "before"},
          %{"functionCall" => %{"name" => "read", "args" => %{}}},
          %{"text" => "after"}
        ])

      d = run(:google, [stream, "data: [DONE]\n\n"]) |> done()
      assert types(d) == ["text", "tool_call", "text"], "got #{inspect(types(d))}"
    end

    test "splitting the same parts across SSE events does not change the final content" do
      parts = [
        %{"text" => "a"},
        %{"thought" => true, "text" => "T"},
        %{"text" => "b"},
        %{"functionCall" => %{"name" => "read", "args" => %{"path" => "a"}}}
      ]

      single = run(:google, [gemini(parts), "data: [DONE]\n\n"]) |> done()
      split = run(:google, Enum.map(parts, &gemini([&1])) ++ ["data: [DONE]\n\n"]) |> done()

      assert split.content == single.content
    end

    test "interleaved thought/text across events is not merged out of order" do
      chunks = [
        gemini([%{"thought" => true, "text" => "t1"}]),
        gemini([%{"text" => "a"}]),
        gemini([%{"thought" => true, "text" => "t2"}]),
        gemini([%{"text" => "b"}]),
        "data: [DONE]\n\n"
      ]

      d = run(:google, chunks) |> done()
      assert types(d) == ["thinking", "text", "thinking", "text"], "got #{inspect(d.content)}"
    end
  end

  describe "OpenAI Responses API and null fields" do
    test "response.completed ends the stream with a :done event and usage" do
      chunks = [
        sse(%{"type" => "response.output_text.delta", "content_index" => 0, "delta" => "hi"}),
        sse(%{
          "type" => "response.completed",
          "response" => %{"usage" => %{"input_tokens" => 5, "output_tokens" => 7}}
        })
      ]

      d = run(:openai, chunks) |> done()
      assert d != nil, "no :done emitted for response.completed (stream has no [DONE] marker)"
      assert d.usage["output_tokens"] == 7
    end

    test "Responses API function calls produce toolcall_delta events and a tool_call block" do
      chunks = [
        sse(%{
          "type" => "response.output_item.added",
          "output_index" => 0,
          "item" => %{"type" => "function_call", "call_id" => "call_1", "name" => "read"}
        }),
        sse(%{
          "type" => "response.function_call_arguments.delta",
          "output_index" => 0,
          "delta" => ~s({"path":"a"})
        }),
        sse(%{"type" => "response.completed", "response" => %{}})
      ]

      events = run(:openai, chunks)

      assert Enum.any?(events, &match?({:toolcall_delta, _}, &1)),
             "tool call events dropped: #{inspect(events)}"
    end

    test "a tool_calls delta with \"arguments\": null does not raise" do
      chunk =
        sse(%{
          "choices" => [
            %{
              "delta" => %{
                "tool_calls" => [
                  %{
                    "index" => 0,
                    "id" => "c1",
                    "function" => %{"name" => "read", "arguments" => nil}
                  }
                ]
              }
            }
          ]
        })

      assert {:ok, _} = safe(fn -> run(:openai, [chunk]) end)
    end

    test "a response.output_text.delta with \"delta\": null does not raise" do
      chunk = sse(%{"type" => "response.output_text.delta", "content_index" => 0, "delta" => nil})
      assert {:ok, _} = safe(fn -> run(:openai, [chunk]) end)
    end

    test "a chat-completions choice with \"delta\": null does not raise" do
      chunk = sse(%{"choices" => [%{"delta" => nil, "finish_reason" => "stop"}]})
      assert {:ok, _} = safe(fn -> run(:openai, [chunk]) end)
    end
  end

  describe "unknown Anthropic blocks" do
    test "redacted_thinking blocks are preserved, not turned into empty text" do
      chunks = [
        sse(%{
          "type" => "content_block_start",
          "index" => 0,
          "content_block" => %{"type" => "redacted_thinking", "data" => "opaque"}
        }),
        sse(%{"type" => "message_stop"})
      ]

      d = run(:anthropic, chunks) |> done()

      assert Enum.any?(
               d.content,
               &(&1["type"] == "redacted_thinking" and &1["data"] == "opaque")
             ),
             "got #{inspect(d.content)}"
    end

    test "server_tool_use blocks do not become empty text blocks" do
      chunks = [
        sse(%{
          "type" => "content_block_start",
          "index" => 0,
          "content_block" => %{
            "type" => "server_tool_use",
            "id" => "srv_1",
            "name" => "web_search"
          }
        }),
        sse(%{"type" => "message_stop"})
      ]

      d = run(:anthropic, chunks) |> done()
      refute %{"type" => "text", "text" => ""} in d.content, "got #{inspect(d.content)}"
    end
  end

  describe "SSE framing" do
    test "bare CR line endings are honoured" do
      payload =
        Jason.encode!(%{
          "type" => "content_block_delta",
          "index" => 0,
          "delta" => %{"type" => "text_delta", "text" => "hi"}
        })

      events = run(:anthropic, ["data: " <> payload <> "\r\r" <> "data: " <> payload <> "\r\r"])
      deltas = Enum.filter(events, &match?({:text_delta, %{delta: "hi"}}, &1))
      assert length(deltas) == 2, "got #{inspect(events)}"
    end

    test "a data event split over several data: lines is joined" do
      events =
        run(:anthropic, [
          ~s(data: {"type":"content_block_delta","index":0,\n),
          ~s(data: "delta":{"type":"text_delta","text":"hi"}}\n\n)
        ])

      refute Enum.any?(events, &match?({:error, _}, &1)),
             "multi-line data produced #{inspect(events)}"

      assert Enum.any?(events, &match?({:text_delta, %{delta: "hi"}}, &1))
    end
  end

  describe "partial tool arguments" do
    # Every delta re-decodes the whole buffer to build `partial_args`, so the cost of a stream is
    # quadratic in its size: doubling the argument multiplies the time by about 3.5 to 4. Linear
    # work per delta would give about 2 (the ratio of the second run to the first). A quadratic
    # repair inside one call would give about 8. The test compares two sizes instead of reading
    # the clock against a fixed limit, because the absolute time depends on the machine.
    test "doubling a streamed tool argument does not push the cost past the quadratic bound" do
      small = tool_argument_chunks(50_000)
      large = tool_argument_chunks(100_000)

      small_micros = best_of(3, fn -> feed_counting(small) end)
      large_micros = best_of(3, fn -> feed_counting(large) end)
      ratio = large_micros / max(small_micros, 1)

      assert ratio < 6.0,
             "doubling the argument took #{Float.round(ratio, 2)} times as long " <>
               "(#{div(small_micros, 1000)} ms -> #{div(large_micros, 1000)} ms); " <>
               "per-delta work grew faster than the size of the buffer"

      # Sanity bound only. It catches a hang, not a slowdown.
      assert large_micros < 10_000_000
    end

    test "a truncated \\u escape keeps the already-streamed arguments" do
      assert %{"a" => "hello" <> _} = StreamNormalizer.parse_partial_json(~S({"a":"hello \u00))
    end
  end

  describe "Property-Based Tests: StreamNormalizer Invariants" do
    property "arbitrary sequences of text deltas preserve exact concatenated text across all providers" do
      check all(
              provider <- member_of([:anthropic, :openai, :google]),
              deltas <-
                list_of(string(:printable, min_length: 1, max_length: 25),
                  min_length: 1,
                  max_length: 20
                ),
              max_runs: 60
            ) do
        stream = build_text_stream(provider, deltas)
        events = run(provider, [stream])

        emitted_text =
          events
          |> Enum.flat_map(fn
            {:text_delta, %{delta: d}} -> [d]
            _ -> []
          end)
          |> Enum.join("")

        expected_text = Enum.join(deltas, "")
        assert emitted_text == expected_text

        done_payload = done(events)
        assert done_payload != nil

        done_text =
          done_payload.content
          |> Enum.flat_map(fn
            %{"type" => "text", "text" => t} -> [t]
            _ -> []
          end)
          |> Enum.join("")

        assert done_text == expected_text
      end
    end

    property "arbitrary chunk boundaries produce identical normalized events across all providers" do
      check all(
              provider <- member_of([:anthropic, :openai, :google]),
              deltas <-
                list_of(string(:alphanumeric, min_length: 1, max_length: 20),
                  min_length: 1,
                  max_length: 12
                ),
              chunk_sizes <- list_of(integer(1..29), min_length: 3, max_length: 30),
              max_runs: 60
            ) do
        stream = build_text_stream(provider, deltas)
        ref_events = run(provider, [stream])
        chunked_events = run(provider, split_binary_by_sizes(stream, chunk_sizes))

        assert chunked_events == ref_events
      end
    end

    property "terminal :done events are never duplicated even with repeated terminal markers" do
      check all(
              provider <- member_of([:anthropic, :openai, :google]),
              deltas <-
                list_of(string(:alphanumeric, min_length: 1, max_length: 15),
                  min_length: 1,
                  max_length: 8
                ),
              extra_terminals <- integer(1..5),
              max_runs: 50
            ) do
        base_stream = build_text_stream(provider, deltas)
        repeated_terminals = String.duplicate(terminal_frame(provider), extra_terminals)
        events = run(provider, [base_stream, repeated_terminals, "data: [DONE]\n\n"])

        done_events = Enum.filter(events, &match?({:done, _}, &1))
        assert length(done_events) == 1
      end
    end
  end

  defp build_text_stream(:anthropic, deltas) do
    start =
      sse(%{
        "type" => "content_block_start",
        "index" => 0,
        "content_block" => %{"type" => "text", "text" => ""}
      })

    delta_frames =
      Enum.map(deltas, fn d ->
        sse(%{
          "type" => "content_block_delta",
          "index" => 0,
          "delta" => %{"type" => "text_delta", "text" => d}
        })
      end)

    Enum.join([start | delta_frames] ++ [terminal_frame(:anthropic)], "")
  end

  defp build_text_stream(:openai, deltas) do
    delta_frames =
      Enum.map(deltas, fn d ->
        sse(%{"choices" => [%{"index" => 0, "delta" => %{"content" => d}}]})
      end)

    Enum.join(delta_frames ++ [terminal_frame(:openai)], "")
  end

  defp build_text_stream(:google, deltas) do
    delta_frames = Enum.map(deltas, fn d -> gemini([%{"text" => d}]) end)
    Enum.join(delta_frames ++ [terminal_frame(:google)], "")
  end

  defp terminal_frame(:anthropic), do: sse(%{"type" => "message_stop"})
  defp terminal_frame(:openai), do: "data: [DONE]\n\n"

  defp terminal_frame(:google),
    do:
      gemini([], %{"candidates" => [%{"content" => %{"parts" => []}, "finishReason" => "STOP"}]})
end
