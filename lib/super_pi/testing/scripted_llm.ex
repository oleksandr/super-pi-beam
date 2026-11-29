# Compiled only for tests, or when the host app sets `config :super_pi, :testing, true`.
if Mix.env() == :test or Application.compile_env(:super_pi, :testing, false) do
  defmodule SuperPi.Testing.ScriptedLLM do
    @moduledoc """
    A queue of model replies, for tests that do not need the provider and the wire format.

    `responder/1` returns a function for the `:llm_responder` option of a machine (or for
    `SuperPi.Testing.RuntimeOverrides`). Each model request takes the next step off the queue. A
    request that finds the queue empty gets `{:error, :script_exhausted}`, so a test that expects
    one reply fewer than the harness asks for fails with a clear turn error.

    A step is one reply. It is one of:

      * `text("...")` or `tool_call("name", %{...})` - a reply with that one part
      * a list of those - a reply with several parts, for example text and two tool calls
      * `{:error, reason}` - the request fails
      * a function of arity 1 - it gets the request payload and returns any of the above. Use it
        to answer by request content.

    To test the provider, SSE parsing and `SuperPi.AI.StreamNormalizer` too, use
    `SuperPi.Testing.FakeLLM`.
    """

    use Agent

    @type part :: {:text, String.t()} | {:tool_call, String.t(), map()}
    @type step ::
            part() | [part()] | {:error, term()} | (map() -> part() | [part()] | {:error, term()})
    @type t :: pid()

    @doc "A reply with one text part."
    @spec text(String.t()) :: part()
    def text(string) when is_binary(string), do: {:text, string}

    @doc "A reply with one tool call. The id is `call_N`, counted over the whole script."
    @spec tool_call(String.t(), map()) :: part()
    def tool_call(name, args \\ %{}) when is_binary(name) and is_map(args),
      do: {:tool_call, name, args}

    @doc "Starts an empty queue. Options: `:steps`, the first steps."
    @spec start_link(keyword()) :: Agent.on_start()
    def start_link(opts \\ []) do
      Agent.start_link(fn ->
        %{queue: Keyword.get(opts, :steps, []), payloads: [], calls: 0}
      end)
    end

    @doc "A child spec, so `start_supervised!({ScriptedLLM, steps: [...]})` works."
    @spec child_spec(keyword()) :: Supervisor.child_spec()
    def child_spec(opts) do
      %{
        id: {__MODULE__, make_ref()},
        start: {__MODULE__, :start_link, [opts]},
        restart: :temporary
      }
    end

    @doc "Appends steps to the queue."
    @spec push(t(), [step()]) :: :ok
    def push(script, steps) when is_list(steps) do
      Agent.update(script, fn state -> %{state | queue: state.queue ++ steps} end)
    end

    @doc "The request payloads so far, oldest first."
    @spec payloads(t()) :: [map()]
    def payloads(script), do: script |> Agent.get(& &1.payloads) |> Enum.reverse()

    @doc "The number of steps that no request has taken yet."
    @spec remaining(t()) :: non_neg_integer()
    def remaining(script), do: Agent.get(script, &length(&1.queue))

    @doc "The function for the `:llm_responder` option."
    @spec responder(t()) :: (map(), term() -> {:ok, map()} | {:error, term()})
    def responder(script) do
      fn payload, _ctx -> reply(script, payload) end
    end

    defp reply(script, payload) do
      popped =
        Agent.get_and_update(script, fn state ->
          state = %{state | payloads: [payload | state.payloads]}

          case state.queue do
            [] -> {:empty, state}
            [step | rest] -> {{:step, step}, %{state | queue: rest}}
          end
        end)

      case popped do
        :empty -> {:error, :script_exhausted}
        {:step, step} -> step |> resolve(payload) |> to_reply(script)
      end
    end

    defp resolve(step, payload) when is_function(step, 1), do: resolve(step.(payload), payload)
    defp resolve(step, _payload), do: step

    defp to_reply({:error, _reason} = error, _script), do: error
    defp to_reply(parts, script) when is_list(parts), do: build(parts, script)
    defp to_reply(part, script), do: build([part], script)

    defp build(parts, script) do
      content =
        Enum.map(parts, fn
          {:text, text} ->
            %{"type" => "text", "text" => text}

          {:tool_call, name, args} ->
            n =
              Agent.get_and_update(script, fn state ->
                {state.calls + 1, %{state | calls: state.calls + 1}}
              end)

            %{"type" => "tool_call", "id" => "call_#{n}", "name" => name, "arguments" => args}
        end)

      {:ok, %{"role" => "assistant", "content" => content}}
    end
  end
end
