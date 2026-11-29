# Compiled only for tests, or when the host app sets `config :super_pi, :testing, true`.
if Mix.env() == :test or Application.compile_env(:super_pi, :testing, false) do
  defmodule SuperPi.Testing.FakeLLM.Wire do
    @moduledoc """
    Encodes `SuperPi.Testing.FakeLLM` script steps as the stream of one provider API.

    | Format | Endpoint |
    |---|---|
    | `:anthropic` | `POST /v1/messages` |
    | `:openai_chat` | `POST <base>/chat/completions` |
    | `:openai_responses` | `POST <base>/responses` |
    | `:gemini` | `POST <base>/<model>:streamGenerateContent` |

    The functions are pure. `new/2` makes the encoder state. `start/1`, `step/2` and `finish/1` each
    return `{iodata, state}`, and the caller sends the bytes in order. A model reply is: `start`, any
    number of text and tool-call steps, then `finish`.
    """

    @type format :: :anthropic | :openai_chat | :openai_responses | :gemini

    @typedoc "Encoder state. Opaque."
    @type t :: %{
            format: format(),
            model: String.t(),
            usage: {non_neg_integer(), non_neg_integer()},
            # `:text` while a text block is open, so the next text step extends it.
            open: nil | :text,
            block_index: non_neg_integer(),
            tool_count: non_neg_integer(),
            text: String.t()
          }

    @default_usage {10, 5}

    @doc "The format of a request path, or `:unknown`."
    @spec format_for_path(String.t()) :: format() | :unknown
    def format_for_path(path) do
      cond do
        String.ends_with?(path, "/v1/messages") -> :anthropic
        String.ends_with?(path, "/chat/completions") -> :openai_chat
        String.ends_with?(path, "/responses") -> :openai_responses
        String.contains?(path, ":streamGenerateContent") -> :gemini
        true -> :unknown
      end
    end

    @doc "A fresh encoder state."
    @spec new(format(), String.t()) :: t()
    def new(format, model) do
      %{
        format: format,
        model: model,
        usage: @default_usage,
        open: nil,
        block_index: 0,
        tool_count: 0,
        text: ""
      }
    end

    @doc "The bytes that open a reply."
    @spec start(t()) :: {iodata(), t()}
    def start(%{format: :anthropic} = st) do
      message = %{
        "id" => "msg_fake",
        "type" => "message",
        "role" => "assistant",
        "model" => st.model,
        "content" => [],
        "usage" => %{"input_tokens" => 0, "output_tokens" => 1}
      }

      {event("message_start", %{"type" => "message_start", "message" => message}), st}
    end

    def start(%{format: :openai_chat} = st), do: {chat_chunk(st, %{"role" => "assistant"}), st}

    def start(%{format: :openai_responses} = st) do
      {event("response.created", %{
         "type" => "response.created",
         "response" => %{"id" => "resp_fake", "status" => "in_progress"}
       }), st}
    end

    def start(%{format: :gemini} = st), do: {[], st}

    @doc """
    Encodes one content step: `{:text, s}`, `{:tool_call, id, name, args}` (the id may be `nil`),
    `{:usage, input, output}` or `{:stream_error, kind}`.
    """
    @spec step(t(), tuple()) :: {iodata(), t()}
    def step(st, {:usage, input, output}), do: {[], %{st | usage: {input, output}}}

    def step(st, {:text, text}), do: text(st, text)

    def step(st, {:tool_call, id, name, args}), do: tool_call(st, id, name, args)

    def step(st, {:stream_error, kind}), do: {stream_error(st, kind), st}

    @doc "The bytes that end a reply: stop reason, usage and the terminal event."
    @spec finish(t()) :: {iodata(), t()}
    def finish(st) do
      {closed, st} = close_block(st)
      {[closed, terminal(st)], st}
    end

    # --- Text ---

    defp text(%{format: :anthropic, open: :text} = st, text) do
      {event("content_block_delta", %{
         "type" => "content_block_delta",
         "index" => st.block_index - 1,
         "delta" => %{"type" => "text_delta", "text" => text}
       }), st}
    end

    defp text(%{format: :anthropic} = st, text) do
      {closed, st} = close_block(st)
      index = st.block_index

      open =
        event("content_block_start", %{
          "type" => "content_block_start",
          "index" => index,
          "content_block" => %{"type" => "text", "text" => ""}
        })

      {delta, st} = text(%{st | open: :text, block_index: index + 1}, text)
      {[closed, open, delta], st}
    end

    defp text(%{format: :openai_chat} = st, text) do
      {chat_chunk(st, %{"content" => text}), %{st | open: :text}}
    end

    defp text(%{format: :openai_responses, open: :text} = st, text) do
      {responses_text_delta(st, text), %{st | text: st.text <> text}}
    end

    defp text(%{format: :openai_responses} = st, text) do
      {closed, st} = close_block(st)
      index = st.block_index

      added = [
        event("response.output_item.added", %{
          "type" => "response.output_item.added",
          "output_index" => index,
          "item" => %{
            "type" => "message",
            "id" => "msg_#{index}",
            "role" => "assistant",
            "content" => []
          }
        }),
        event("response.content_part.added", %{
          "type" => "response.content_part.added",
          "output_index" => index,
          "content_index" => 0,
          "part" => %{"type" => "output_text", "text" => ""}
        })
      ]

      st = %{st | open: :text, block_index: index + 1, text: text}
      {[closed, added, responses_text_delta(st, text)], st}
    end

    defp text(%{format: :gemini} = st, text) do
      {gemini_chunk(%{"content" => %{"role" => "model", "parts" => [%{"text" => text}]}}), st}
    end

    defp responses_text_delta(st, text) do
      event("response.output_text.delta", %{
        "type" => "response.output_text.delta",
        "output_index" => st.block_index - 1,
        "content_index" => 0,
        "delta" => text
      })
    end

    # --- Tool calls ---
    #
    # Arguments go out in two pieces, so a test sees a call whose arguments are still incomplete.

    defp tool_call(st, id, name, args) do
      {closed, st} = close_block(st)
      n = st.tool_count
      json = if is_binary(args), do: args, else: Jason.encode!(args)
      {first, second} = String.split_at(json, div(String.length(json), 2))
      st = %{st | tool_count: n + 1}
      {bytes, st} = encode_tool_call(st, id, n, name, json, {first, second})
      {[closed, bytes], st}
    end

    defp default_id(:anthropic, n), do: "toolu_#{n + 1}"
    defp default_id(_format, n), do: "call_#{n + 1}"

    defp encode_tool_call(%{format: :anthropic} = st, id, n, name, _json, {first, second}) do
      id = id || default_id(:anthropic, n)
      index = st.block_index

      bytes = [
        event("content_block_start", %{
          "type" => "content_block_start",
          "index" => index,
          "content_block" => %{"type" => "tool_use", "id" => id, "name" => name, "input" => %{}}
        }),
        anthropic_json_delta(index, first),
        anthropic_json_delta(index, second),
        event("content_block_stop", %{"type" => "content_block_stop", "index" => index})
      ]

      {bytes, %{st | block_index: index + 1}}
    end

    defp encode_tool_call(%{format: :openai_chat} = st, id, n, name, _json, {first, second}) do
      id = id || default_id(:openai_chat, n)

      bytes = [
        chat_chunk(st, %{
          "tool_calls" => [
            %{
              "index" => n,
              "id" => id,
              "type" => "function",
              "function" => %{"name" => name, "arguments" => first}
            }
          ]
        }),
        chat_chunk(st, %{
          "tool_calls" => [%{"index" => n, "function" => %{"arguments" => second}}]
        })
      ]

      {bytes, st}
    end

    defp encode_tool_call(%{format: :openai_responses} = st, id, n, name, json, {first, second}) do
      id = id || default_id(:openai_responses, n)
      index = st.block_index

      item = %{
        "type" => "function_call",
        "id" => "fc_#{index}",
        "call_id" => id,
        "name" => name
      }

      bytes = [
        event("response.output_item.added", %{
          "type" => "response.output_item.added",
          "output_index" => index,
          "item" => Map.put(item, "arguments", "")
        }),
        responses_args_delta(index, first),
        responses_args_delta(index, second),
        event("response.function_call_arguments.done", %{
          "type" => "response.function_call_arguments.done",
          "output_index" => index,
          "arguments" => json
        }),
        event("response.output_item.done", %{
          "type" => "response.output_item.done",
          "output_index" => index,
          "item" => Map.put(item, "arguments", json)
        })
      ]

      {bytes, %{st | block_index: index + 1}}
    end

    defp encode_tool_call(%{format: :gemini} = st, id, _n, name, json, _pieces) do
      # A Gemini call carries an object. Raw text that is not JSON can only go out as a string.
      args = with {:ok, decoded} <- Jason.decode(json), do: decoded, else: (_ -> json)
      call = %{"name" => name, "args" => args}
      # Gemini ids are optional. The normalizer invents `fc_N` when the API sends none.
      call = if id, do: Map.put(call, "id", id), else: call

      {gemini_chunk(%{"content" => %{"role" => "model", "parts" => [%{"functionCall" => call}]}}),
       st}
    end

    defp anthropic_json_delta(index, piece) do
      event("content_block_delta", %{
        "type" => "content_block_delta",
        "index" => index,
        "delta" => %{"type" => "input_json_delta", "partial_json" => piece}
      })
    end

    defp responses_args_delta(index, piece) do
      event("response.function_call_arguments.delta", %{
        "type" => "response.function_call_arguments.delta",
        "output_index" => index,
        "delta" => piece
      })
    end

    # --- Closing a block and the terminal events ---

    defp close_block(%{open: nil} = st), do: {[], st}

    defp close_block(%{format: :anthropic} = st) do
      {event("content_block_stop", %{
         "type" => "content_block_stop",
         "index" => st.block_index - 1
       }), %{st | open: nil}}
    end

    defp close_block(%{format: :openai_responses} = st) do
      index = st.block_index - 1

      bytes = [
        event("response.output_text.done", %{
          "type" => "response.output_text.done",
          "output_index" => index,
          "content_index" => 0,
          "text" => st.text
        }),
        event("response.output_item.done", %{
          "type" => "response.output_item.done",
          "output_index" => index,
          "item" => %{
            "type" => "message",
            "id" => "msg_#{index}",
            "role" => "assistant",
            "content" => [%{"type" => "output_text", "text" => st.text}]
          }
        })
      ]

      {bytes, %{st | open: nil, text: ""}}
    end

    defp close_block(st), do: {[], %{st | open: nil}}

    defp terminal(%{format: :anthropic} = st) do
      {input, output} = st.usage

      [
        event("message_delta", %{
          "type" => "message_delta",
          "delta" => %{"stop_reason" => stop_reason(st), "stop_sequence" => nil},
          "usage" => %{"input_tokens" => input, "output_tokens" => output}
        }),
        event("message_stop", %{"type" => "message_stop"})
      ]
    end

    defp terminal(%{format: :openai_chat} = st) do
      {input, output} = st.usage

      [
        chat_chunk(st, %{}, stop_reason(st)),
        data(%{
          "id" => "chatcmpl-fake",
          "object" => "chat.completion.chunk",
          "model" => st.model,
          "choices" => [],
          "usage" => %{"prompt_tokens" => input, "completion_tokens" => output}
        }),
        "data: [DONE]\n\n"
      ]
    end

    defp terminal(%{format: :openai_responses} = st) do
      {input, output} = st.usage

      event("response.completed", %{
        "type" => "response.completed",
        "response" => %{
          "id" => "resp_fake",
          "status" => "completed",
          "usage" => %{"input_tokens" => input, "output_tokens" => output}
        }
      })
    end

    defp terminal(%{format: :gemini} = st) do
      {input, output} = st.usage

      data(%{
        "candidates" => [%{"finishReason" => "STOP", "index" => 0}],
        "usageMetadata" => %{
          "promptTokenCount" => input,
          "candidatesTokenCount" => output,
          "totalTokenCount" => input + output
        }
      })
    end

    defp stop_reason(%{format: :anthropic, tool_count: 0}), do: "end_turn"
    defp stop_reason(%{format: :anthropic}), do: "tool_use"
    defp stop_reason(%{tool_count: 0}), do: "stop"
    defp stop_reason(_st), do: "tool_calls"

    # --- Errors inside a 200 stream ---

    defp stream_error(%{format: :anthropic}, kind) do
      event("error", %{"type" => "error", "error" => error_body(kind)})
    end

    defp stream_error(%{format: :openai_chat}, kind), do: data(%{"error" => error_body(kind)})

    defp stream_error(%{format: :openai_responses}, kind) do
      event("error", %{"type" => "error", "error" => error_body(kind)})
    end

    # `:overloaded` is UNAVAILABLE (503), which is retryable. `:invalid` is INVALID_ARGUMENT (400).
    defp stream_error(%{format: :gemini}, :overloaded) do
      data(%{
        "error" => %{
          "code" => 503,
          "status" => "UNAVAILABLE",
          "message" => message(:overloaded)
        }
      })
    end

    defp stream_error(%{format: :gemini}, :invalid) do
      data(%{
        "error" => %{
          "code" => 400,
          "status" => "INVALID_ARGUMENT",
          "message" => message(:invalid)
        }
      })
    end

    # `:overloaded` is a retryable error type for Anthropic and OpenAI. `:invalid` is not.
    defp error_body(:overloaded),
      do: %{"type" => "overloaded_error", "message" => message(:overloaded)}

    defp error_body(:invalid),
      do: %{"type" => "invalid_request_error", "message" => message(:invalid)}

    defp message(:overloaded), do: "Overloaded"
    defp message(:invalid), do: "Invalid request"

    @doc """
    The JSON body of an HTTP error response for `format`. Every API puts the text under
    `error.message`.
    """
    @spec error_response(format(), pos_integer(), String.t()) :: String.t()
    def error_response(:anthropic, _status, message) do
      Jason.encode!(%{
        "type" => "error",
        "error" => %{"type" => "api_error", "message" => message}
      })
    end

    def error_response(:gemini, status, message) do
      Jason.encode!(%{"error" => %{"code" => status, "message" => message}})
    end

    def error_response(_format, _status, message) do
      Jason.encode!(%{"error" => %{"message" => message, "type" => "api_error"}})
    end

    # --- Framing ---

    defp event(name, payload), do: ["event: ", name, "\ndata: ", Jason.encode!(payload), "\n\n"]

    defp data(payload), do: ["data: ", Jason.encode!(payload), "\n\n"]

    defp gemini_chunk(candidate) do
      data(%{"candidates" => [Map.put(candidate, "index", 0)]})
    end

    defp chat_chunk(st, delta, finish \\ nil) do
      data(%{
        "id" => "chatcmpl-fake",
        "object" => "chat.completion.chunk",
        "model" => st.model,
        "choices" => [%{"index" => 0, "delta" => delta, "finish_reason" => finish}]
      })
    end
  end
end
