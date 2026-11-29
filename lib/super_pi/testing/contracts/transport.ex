defmodule SuperPi.Testing.Contracts.Transport do
  @moduledoc """
  A shared test suite for the interfaces that front the conversation machine: Gateway HTTP,
  JSON-RPC, ACP, AG-UI and MCP.

      defmodule GatewayContractTest do
        use SuperPi.Testing.Contracts.Transport, adapter: SuperPi.Testing.Contracts.Transport.Gateway
      end

  Every transport runs the same scripted conversation. The runtime overrides
  (`SuperPi.RuntimeOverrides`) replace the model and the tool executor, so the run needs no
  network and the transport code is real:

  1. The user says `go`. The model calls the tool `read` with `{"path": "contract.txt"}`.
  2. The tool executor answers and reports the call to the test process.
  3. The model answers `The answer is 42`, in two text deltas.
  4. The user says `again`. The model answers `second turn`. The test reads the model request to
     see whether the first turn is in the history.

  ## Adapters

  A transport is a module that implements this behaviour. `capabilities/0` tells what the
  transport can show to a client, and `open/1`, `prompt/3` and `close/1` drive one session.

  | Capability | Meaning |
  |---|---|
  | `:prompt` | A prompt gets the final answer text. |
  | `:tool_call` | A prompt that makes the model call a tool runs the tool once, with the arguments of the model. |
  | `:streaming` | The answer arrives as text chunk events, not only as the final message. The chunks join to the answer. A renderer may merge deltas, so the count of chunks is not fixed. |
  | `:tool_events` | The client is told that the tool `read` ran. |
  | `:session_continuity` | A second prompt in the same session reaches the model with the first turn in its history. |

  `capabilities/0` returns `:supported` or `{:unsupported, reason}` for every capability. The
  suite makes one test per capability and transport. A capability that is not supported becomes a
  skipped test, and the reason shows in the skip tag. A skip is not a pass: the output counts it.
  Set `STRICT=1` when the suite compiles, and an unsupported capability becomes a failing test.

      STRICT=1 mix test test/super_pi/testing/contracts/transport_contract_test.exs

  `STRICT` is read when the test module compiles, because ExUnit cannot skip a test at run time.
  Run `mix test --force`, or touch the test file, after you change it.

  The generated module uses `SuperPi.DataCase` and is not `async`, because the runtime overrides
  are global.

  ## Compilation

  This module compiles in every environment. The macro references `ExUnit` in the generated
  module only.
  """

  @compile {:no_warn_undefined, [ExUnit.Assertions]}

  @type capability :: :prompt | :tool_call | :streaming | :tool_events | :session_continuity
  @type session :: term()
  @type reply :: %{
          required(:text) => String.t(),
          optional(:chunks) => [String.t()] | nil,
          optional(:tools) => [String.t()] | nil
        }

  @capabilities [:prompt, :tool_call, :streaming, :tool_events, :session_continuity]

  @doc "A short name for test titles, for example `\"gateway\"`."
  @callback id() :: String.t()

  @doc "Whether the transport can show each capability."
  @callback capabilities() :: %{capability() => :supported | {:unsupported, String.t()}}

  @doc "Opens a session. Runs in the test process, after the runtime overrides are installed."
  @callback open(opts :: map()) :: session()

  @doc """
  Sends `text` and waits for the turn to end. Returns the reply and the session to use next.

  `:text` is the final answer. `:chunks` are the text chunks that the transport streamed, or `nil`
  when it does not stream. `:tools` are the names of the tools that the transport reported, or
  `nil`. Option `stream: true` asks a transport that can choose (HTTP) to stream.
  """
  @callback prompt(session(), text :: String.t(), opts :: keyword()) :: {reply(), session()}

  @doc "Closes the session and frees what `open/1` started."
  @callback close(session()) :: :ok

  # What the scripted model and tool say. The adapters and the tests share them.
  @answer "The answer is 42"
  @chunks ["The answer ", "is 42"]
  @second_answer "second turn"
  @tool_args %{"path" => "contract.txt"}

  @doc "The final text of the first turn."
  @spec answer() :: String.t()
  def answer, do: @answer

  @doc "The text chunks of the first turn."
  @spec chunks() :: [String.t()]
  def chunks, do: @chunks

  @doc "The final text of the second turn."
  @spec second_answer() :: String.t()
  def second_answer, do: @second_answer

  @doc "The arguments of the tool call."
  @spec tool_args() :: map()
  def tool_args, do: @tool_args

  @doc "The capabilities, in the order that the suite tests them."
  @spec capabilities() :: [capability()]
  def capabilities, do: @capabilities

  @doc """
  The overrides for `SuperPi.RuntimeOverrides`. The model and the tool executor report to
  `test_pid`: `{:llm_payload, payload}` for each model request and `{:tool_called, name, args}`
  for each tool call.
  """
  @spec overrides(pid()) :: keyword()
  def overrides(test_pid) do
    [
      llm_responder: &respond(test_pid, &1, &2),
      tool_executor: fn name, args, _ctx ->
        send(test_pid, {:tool_called, name, args})
        %{"output" => "42", "details" => %{}}
      end
    ]
  end

  defp respond(test_pid, payload, ctx) do
    send(test_pid, {:llm_payload, payload})
    {last_user, after_user} = split_at_last_user(payload.messages)

    cond do
      Enum.any?(after_user, &(&1["role"] == "tool")) ->
        stream(ctx, @chunks)
        {:ok, assistant_text(@answer)}

      text_of(last_user) =~ "go" ->
        {:ok,
         %{
           "role" => "assistant",
           "content" => [
             %{
               "type" => "tool_call",
               "id" => "call_1",
               "name" => "read",
               "arguments" => @tool_args
             }
           ]
         }}

      true ->
        stream(ctx, [@second_answer])
        {:ok, assistant_text(@second_answer)}
    end
  end

  defp stream(ctx, chunks) do
    for chunk <- chunks do
      ctx.emit_event.(%{"type" => "text_delta", "index" => 0, "delta" => chunk})
    end
  end

  defp assistant_text(text),
    do: %{"role" => "assistant", "content" => [%{"type" => "text", "text" => text}]}

  defp split_at_last_user(messages) do
    reversed = Enum.reverse(messages)
    {after_rev, rest} = Enum.split_while(reversed, &(&1["role"] != "user"))
    {List.first(rest) || %{}, Enum.reverse(after_rev)}
  end

  @doc "The text of a message with a string or a list of content blocks."
  @spec text_of(map()) :: String.t()
  def text_of(%{"content" => content}) when is_binary(content), do: content

  def text_of(%{"content" => content}) when is_list(content) do
    Enum.map_join(content, "", fn
      %{"text" => text} when is_binary(text) -> text
      _other -> ""
    end)
  end

  def text_of(_message), do: ""

  @doc "Every `{:llm_payload, payload}` message in the mailbox of the caller, oldest first."
  @spec drain_payloads() :: [map()]
  def drain_payloads do
    receive do
      {:llm_payload, payload} -> [payload | drain_payloads()]
    after
      0 -> []
    end
  end

  @doc "Every `{:tool_called, name, args}` message in the mailbox of the caller, oldest first."
  @spec drain_tool_calls() :: [{String.t(), map()}]
  def drain_tool_calls do
    receive do
      {:tool_called, name, args} -> [{name, args} | drain_tool_calls()]
    after
      0 -> []
    end
  end

  @doc false
  defmacro __using__(opts) do
    adapter = Keyword.fetch!(opts, :adapter)

    quote bind_quoted: [adapter: adapter] do
      use SuperPi.DataCase, async: false

      alias SuperPi.Testing.Contracts.Transport, as: TransportContract

      @contract_adapter adapter
      @contract_strict System.get_env("STRICT") == "1"

      setup do
        SuperPi.Tools.ensure_catalog_ets!()
        SuperPi.Testing.RuntimeOverrides.install!(TransportContract.overrides(self()))
        session = @contract_adapter.open(%{harness: "super-pi-planner"})
        on_exit(fn -> @contract_adapter.close(session) end)
        %{session: session}
      end

      for capability <- TransportContract.capabilities() do
        title = "#{adapter.id()} #{capability}"

        case Map.fetch!(adapter.capabilities(), capability) do
          :supported ->
            test title, %{session: session} do
              TransportContract.check(unquote(capability), @contract_adapter, session)
            end

          {:unsupported, reason} ->
            if @contract_strict do
              test title do
                flunk("STRICT=1: #{unquote(title)} is not supported: #{unquote(reason)}")
              end
            else
              @tag skip: reason
              test title do
                :ok
              end
            end
        end
      end
    end
  end

  @doc """
  Runs the check of `capability` against `adapter`. Fails the test with a message that names the
  transport and the capability.
  """
  @spec check(capability(), module(), session()) :: :ok
  def check(:prompt, adapter, session) do
    {reply, _session} = adapter.prompt(session, "go", [])
    assert_equal!(adapter, :prompt, reply.text, @answer)
  end

  def check(:tool_call, adapter, session) do
    {_reply, _session} = adapter.prompt(session, "go", [])
    assert_equal!(adapter, :tool_call, drain_tool_calls(), [{"read", @tool_args}])
  end

  def check(:streaming, adapter, session) do
    {reply, _session} = adapter.prompt(session, "go", stream: true)
    chunks = Map.get(reply, :chunks)

    # A renderer may merge deltas that arrive together (AG-UI does), so one chunk is enough.
    if not is_list(chunks) or chunks == [] do
      ExUnit.Assertions.flunk(
        "#{adapter.id()} streaming: expected text chunk events, got #{inspect(chunks)}"
      )
    end

    assert_equal!(adapter, :streaming, Enum.join(chunks), @answer)
  end

  def check(:tool_events, adapter, session) do
    {reply, _session} = adapter.prompt(session, "go", [])
    assert_equal!(adapter, :tool_events, Map.get(reply, :tools), ["read"])
  end

  def check(:session_continuity, adapter, session) do
    {first, session} = adapter.prompt(session, "go", [])
    {second, _session} = adapter.prompt(session, "again", [])
    assert_equal!(adapter, :session_continuity, first.text, @answer)
    assert_equal!(adapter, :session_continuity, second.text, @second_answer)

    history = drain_payloads() |> List.last() |> Map.fetch!(:messages) |> Enum.map(&text_of/1)

    for expected <- ["go", @answer, "again"] do
      unless Enum.any?(history, &(&1 =~ expected)) do
        ExUnit.Assertions.flunk(
          "#{adapter.id()} session_continuity: the second model request lacks #{inspect(expected)}; " <>
            "it has #{inspect(history)}"
        )
      end
    end

    :ok
  end

  defp assert_equal!(adapter, capability, actual, expected) do
    if actual == expected do
      :ok
    else
      ExUnit.Assertions.flunk(
        "#{adapter.id()} #{capability}: expected #{inspect(expected)}, got #{inspect(actual)}"
      )
    end
  end
end
