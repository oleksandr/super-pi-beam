defmodule SuperPi.Testing.Contracts.Provider do
  @moduledoc """
  A shared test suite for implementations of `SuperPi.AI.Provider`.

      defmodule ProviderContractTest do
        use SuperPi.Testing.Contracts.Provider
      end

  The suite runs one fixture set through Anthropic, OpenAI (chat completions and responses),
  Gemini and Mock. A fixture is a script for `SuperPi.Testing.FakeLLM`: text, a tool call,
  parallel tool calls, an HTTP error, rate limiting, overload, an error event in the stream, a
  dropped connection and a truncated stream. Each provider calls the fake over HTTP, so the
  request passes the provider, Req, SSE parsing and `SuperPi.AI.StreamNormalizer`.

  ## What "the same" means

  `normalize/2` reduces the `on_delta` events and the return value of `generate/2` to a value that
  does not depend on the wire format:

  - text deltas become one `{:text, text}`,
  - tool call deltas become one `{:tool_call, id, name, arguments}` per call id,
  - `:done` becomes `{:done, content, usage}`,
  - a retry is `{:retry_after, ms}`,
  - an error is `{:error, class}`, where `class` is `{:http, status}`, `:transport` or
    `:stream_error`.

  Every provider must give the same value for a fixture. Four details of the wire format stay
  out of the value, because they identify the format and no consumer may rely on them: the
  `provider` and `model` labels, the block indexes (OpenAI chat counts tool calls from 1, and a
  text block moves the index of a tool call), the cut of the text and argument deltas, and the
  `stop_reason` string.

  ## Named exceptions

  A difference between providers is not hidden. It is an entry of `exceptions/0` with a name, the
  providers and the fixture it applies to, the value that the provider gives, and the reason. A
  test that meets an exception says its name. An exception that no longer holds fails the test
  of its provider, so it cannot go stale. To remove one, fix the provider and delete the entry.

  | Exception | Provider | Fixture |
  |---|---|---|
  | `gemini_ignores_retry_after` | Gemini | `rate_limited` |
  | `gemini_no_5xx_retry` | Gemini | `overloaded` |
  | `gemini_stream_error_not_retryable` | Gemini | `stream_error` |
  | `mock_echo_only` | Mock | every fixture |

  The fixtures `server_error` and `stream_drop` pin the current behaviour of all providers: an
  HTTP 500 and a connection that drops in the middle of a stream are errors, and nothing retries
  them (R7, `docs/plans/harness-hardening.md` section 7.5). The task that adds the retry changes
  these two values.

  ## Mock

  Mock does not call the network. It ignores the script and answers `Echo: <last user text>`
  with fixed usage, and it emits a text delta without the `:start` and `:done` events. So it takes
  part in the `text` fixture only, through the exception `mock_echo_only`, and the suite checks
  that the echo is consistent.

  The generated module is not `async`, because it points providers at the fake through
  `Application` env.

  ## Compilation

  This module compiles in every environment. The test macro references `ExUnit` in the generated
  module only.
  """

  alias SuperPi.AI.Providers.{Anthropic, Gemini, Mock, OpenAI}
  alias SuperPi.Testing.FakeLLM

  @type provider_id :: :anthropic | :openai_chat | :openai_responses | :gemini | :mock
  @type fixture_id ::
          :text
          | :tool_call
          | :parallel_tool_calls
          | :error
          | :rate_limited
          | :overloaded
          | :server_error
          | :stream_error
          | :stream_drop
          | :truncated
  @type normalized :: {[term()], term()}

  @providers [
    %{id: :anthropic, mod: Anthropic, env: :anthropic, model: "claude-sonnet-5-5"},
    %{id: :openai_chat, mod: OpenAI, env: :openai, model: "gpt-5"},
    %{id: :openai_responses, mod: OpenAI, env: :openai, model: "gpt-6-astra"},
    %{id: :gemini, mod: Gemini, env: :gemini, model: "gemini-3-flash-preview"},
    %{id: :mock, mod: Mock, env: nil, model: "mock"}
  ]

  @tool_args %{"path" => "lib", "depth" => 2}

  @text_content [%{"type" => "text", "text" => "Hello"}]
  @usage %{"input_tokens" => 12, "output_tokens" => 3}
  @default_usage %{"input_tokens" => 10, "output_tokens" => 5}

  # The normalizer emits :done with the partial content after an error event. Every provider does.
  @stream_error_events [
    :start,
    {:text, "x"},
    {:stream_error_event},
    {:done, [%{"type" => "text", "text" => "x"}], @default_usage}
  ]

  @doc "The providers under test, in a fixed order."
  @spec providers() :: [map()]
  def providers, do: @providers

  @doc "The provider entry with `id`."
  @spec provider!(provider_id()) :: map()
  def provider!(id), do: Enum.find(@providers, &(&1.id == id)) || raise("unknown provider #{id}")

  @doc """
  The fixture set. Each fixture has `:turns` (the `FakeLLM` script), `:events` and `:result` (the
  normalized values that every provider must give, see the moduledoc) and `:requests` (how many
  HTTP requests the provider sends).
  """
  @spec fixtures() :: %{fixture_id() => map()}
  def fixtures do
    %{
      text: %{
        turns: [[{:text, "Hel"}, {:text, "lo"}, {:usage, 12, 3}]],
        events: [:start, {:text, "Hello"}, {:done, @text_content, @usage}],
        result: {:ok, @text_content, @usage},
        requests: 1
      },
      tool_call: %{
        turns: [[{:text, "Looking."}, {:tool_call, "call_1", "ls", @tool_args}]],
        events: [
          :start,
          {:text, "Looking."},
          {:tool_call, "call_1", "ls", @tool_args},
          {:done, tool_content(["call_1"], "Looking."), @default_usage}
        ],
        result: {:ok, tool_content(["call_1"], "Looking."), @default_usage},
        requests: 1
      },
      parallel_tool_calls: %{
        turns: [
          [
            {:tool_call, "call_1", "ls", @tool_args},
            {:tool_call, "call_2", "ls", %{"path" => "test"}}
          ]
        ],
        events: [
          :start,
          {:tool_call, "call_1", "ls", @tool_args},
          {:tool_call, "call_2", "ls", %{"path" => "test"}},
          {:done, parallel_content(), @default_usage}
        ],
        result: {:ok, parallel_content(), @default_usage},
        requests: 1
      },
      error: %{
        turns: [[{:status, 400, message: "bad request"}]],
        events: [],
        result: {:error, {:http, 400}},
        requests: 1
      },
      rate_limited: %{
        turns: [[{:status, 429, retry_after: 7}]],
        events: [],
        result: {:retry_after, 7_000},
        requests: 1
      },
      overloaded: %{
        turns: [[{:status, 529, message: "overloaded"}]],
        events: [],
        result: {:retry_after, 2_000},
        requests: 1
      },
      server_error: %{
        turns: [[{:status, 500, message: "upstream failure"}]],
        events: [],
        result: {:error, {:http, 500}},
        requests: 1
      },
      stream_error: %{
        turns: [[{:text, "x"}, {:stream_error, :overloaded}]],
        events: @stream_error_events,
        result: {:retry_after, 2_000},
        requests: 1
      },
      stream_drop: %{
        turns: [[{:text, "part"}, :drop]],
        events: [:start, {:text, "part"}],
        result: {:error, :transport},
        requests: 1
      },
      truncated: %{
        turns: [[{:text, "cut"}, :truncate]],
        events: [:start, {:text, "cut"}],
        result: {:retry_after, 2_000},
        requests: 1
      }
    }
  end

  defp tool_content(ids, text) do
    [%{"type" => "text", "text" => text}] ++
      for id <- ids do
        %{"type" => "tool_call", "id" => id, "name" => "ls", "arguments" => @tool_args}
      end
  end

  defp parallel_content do
    [
      %{"type" => "tool_call", "id" => "call_1", "name" => "ls", "arguments" => @tool_args},
      %{
        "type" => "tool_call",
        "id" => "call_2",
        "name" => "ls",
        "arguments" => %{"path" => "test"}
      }
    ]
  end

  @doc """
  The named differences between providers. Each entry has `:name`, `:providers`, `:fixtures`,
  `:events` and `:result` (the values that the provider gives instead of the shared ones, as
  `{fixture, events, result}` triples under `:expected`), and `:reason`.
  """
  @spec exceptions() :: [map()]
  def exceptions do
    [
      %{
        name: :gemini_ignores_retry_after,
        providers: [:gemini],
        expected: %{rate_limited: {[], {:retry_after, 2_000}}},
        reason:
          "The Gemini client does not read the retry-after header. It waits a fixed 2 s " <>
            "where Anthropic and OpenAI wait the 7 s that the server asked for."
      },
      %{
        name: :gemini_no_5xx_retry,
        providers: [:gemini],
        expected: %{overloaded: {[], {:error, {:http, 529}}}},
        reason: "The Gemini client retries only 429. A 5xx status, here 529, is an error."
      },
      %{
        name: :gemini_stream_error_not_retryable,
        providers: [:gemini],
        expected: %{stream_error: {@stream_error_events, {:error, :stream_error}}},
        reason:
          "The Gemini stream normalizer does not mark an error event as retryable, " <>
            "so an overloaded error inside the stream fails the call."
      },
      %{
        name: :mock_echo_only,
        providers: [:mock],
        expected: %{
          text:
            {[{:text, "Echo: hello"}],
             {:ok, [%{"type" => "text", "text" => "Echo: hello"}], @default_usage}}
        },
        reason:
          "Mock ignores the script. It echoes the last user text with fixed usage, and emits " <>
            "no :start and :done events."
      }
    ]
  end

  @doc "The fixtures that `provider` takes part in."
  @spec fixtures_for(provider_id()) :: [fixture_id()]
  def fixtures_for(:mock), do: [:text]
  def fixtures_for(_provider), do: fixtures() |> Map.keys() |> Enum.sort()

  @doc """
  The expected `{events, result}` of `fixture` for `provider`, and the name of the exception that
  changes it (or `nil`).
  """
  @spec expected(provider_id(), fixture_id()) :: {normalized(), atom() | nil}
  def expected(provider, fixture) do
    shared = fixtures() |> Map.fetch!(fixture) |> then(&{&1.events, &1.result})

    case Enum.find(exceptions(), &(provider in &1.providers and is_map_key(&1.expected, fixture))) do
      nil -> {shared, nil}
      exception -> {Map.fetch!(exception.expected, fixture), exception.name}
    end
  end

  @doc """
  Runs `fixture` through `provider` against `fake` (a started `SuperPi.Testing.FakeLLM`, which
  the caller pointed at the provider). Returns the normalized `{events, result}`.
  """
  @spec run(map(), fixture_id(), GenServer.server()) :: normalized()
  def run(provider, fixture, fake) do
    unless provider.id == :mock, do: FakeLLM.script(fake, fixtures()[fixture].turns)

    {:ok, sink} = Agent.start_link(fn -> [] end)
    on_delta = fn event -> Agent.update(sink, &[event | &1]) end

    result = provider.mod.generate(payload(provider.model), on_delta: on_delta)
    events = sink |> Agent.get(& &1) |> Enum.reverse()
    Agent.stop(sink)
    normalize(events, result)
  end

  defp payload(model) do
    %{
      model: model,
      system_sections: [%{"id" => "core", "content" => "You are a test agent."}],
      messages: [%{"role" => "user", "content" => [%{"type" => "text", "text" => "hello"}]}],
      tools: [%{"name" => "ls", "description" => "List a directory"}]
    }
  end

  @doc "Reduces the `on_delta` events and the `generate/2` result to a wire-format-free value."
  @spec normalize([term()], term()) :: normalized()
  def normalize(events, result) do
    {events |> Enum.reduce([], &fold_event/2) |> Enum.reverse(), normalize_result(result)}
  end

  defp fold_event({:start, _}, acc), do: [:start | acc]

  defp fold_event({:text_delta, %{delta: delta}}, acc), do: add_text(acc, delta)
  # Mock still uses the three-element form.
  defp fold_event({:text_delta, _index, delta}, acc), do: add_text(acc, delta)

  defp fold_event({:toolcall_delta, %{id: id, name: name, partial_args: args}}, acc) do
    if Enum.any?(acc, &match?({:tool_call, ^id, _, _}, &1)) do
      Enum.map(acc, fn
        {:tool_call, ^id, _, _} -> {:tool_call, id, name, args}
        other -> other
      end)
    else
      [{:tool_call, id, name, args} | acc]
    end
  end

  defp fold_event({:done, %{content: content, usage: usage}}, acc),
    do: [{:done, content, take_usage(usage)} | acc]

  defp fold_event({:error, _}, acc), do: [{:stream_error_event} | acc]
  defp fold_event(other, acc), do: [{:unknown_event, other} | acc]

  defp add_text([{:text, text} | rest], delta), do: [{:text, text <> delta} | rest]
  defp add_text(acc, delta), do: [{:text, delta} | acc]

  defp normalize_result({:ok, message}),
    do: {:ok, message["content"], take_usage(message["usage"])}

  defp normalize_result({:retry_after, ms}), do: {:retry_after, ms}
  defp normalize_result({:error, reason}), do: {:error, classify(reason)}

  defp take_usage(usage), do: Map.take(usage || %{}, ["input_tokens", "output_tokens"])

  defp classify({:http_error, status, _message}), do: {:http, status}
  defp classify({:gemini_http_error, status, _body, _raw}), do: {:http, status}
  defp classify({:request_failed, _message}), do: :transport
  defp classify(%Req.TransportError{}), do: :transport
  defp classify(%{reason: _reason}), do: :stream_error
  defp classify(other), do: {:other, inspect(other, limit: 5)}

  # --- The generated suite ---

  @doc false
  defmacro __using__(opts) do
    quote bind_quoted: [opts: opts] do
      use ExUnit.Case, async: false

      alias SuperPi.Testing.Contracts.Provider, as: ProviderContract
      alias SuperPi.Testing.FakeLLM
      alias SuperPi.TestSupport.FakeLLMCase

      @contract_selected Keyword.get(
                           opts,
                           :providers,
                           Enum.map(ProviderContract.providers(), & &1.id)
                         )

      setup do
        for key <- ["GEMINI_API_KEY", "OPENAI_API_KEY", "ANTHROPIC_API_KEY"],
            do: System.delete_env(key)

        :ok
      end

      # One fake per call. The fake records the requests, so a test can prove that the fixture
      # reached the provider.
      defp contract_run(provider, fixture) do
        fake = FakeLLMCase.start!()
        if provider.env, do: FakeLLMCase.point!(fake, provider.env)
        {ProviderContract.run(provider, fixture, fake), fake}
      end

      for provider <- ProviderContract.providers(),
          provider.id in @contract_selected,
          fixture <- ProviderContract.fixtures_for(provider.id) do
        {expected, exception} = ProviderContract.expected(provider.id, fixture)
        label = if exception, do: " (exception #{exception})", else: ""

        test "#{provider.id} gives the normalized sequence of #{fixture}#{label}" do
          provider = ProviderContract.provider!(unquote(provider.id))
          fixture = unquote(fixture)
          {actual, fake} = contract_run(provider, fixture)

          assert actual == unquote(Macro.escape(expected))

          # A fixture that never reached the provider proves nothing.
          if provider.env do
            assert length(FakeLLM.requests(fake)) == ProviderContract.fixtures()[fixture].requests
          end
        end
      end

      for fixture <- ProviderContract.fixtures() |> Map.keys() |> Enum.sort() do
        test "providers without an exception give one sequence for #{fixture}" do
          fixture = unquote(fixture)

          actual =
            for provider <- ProviderContract.providers(),
                provider.id in @contract_selected,
                fixture in ProviderContract.fixtures_for(provider.id),
                {_expected, nil} <- [ProviderContract.expected(provider.id, fixture)],
                into: %{} do
              {actual, _fake} = contract_run(provider, fixture)
              {provider.id, actual}
            end

          assert map_size(actual) >= 2
          assert actual |> Map.values() |> Enum.uniq() |> length() == 1, inspect(actual)
        end
      end

      test "every exception differs from the shared value, so none is stale" do
        for exception <- ProviderContract.exceptions(),
            {fixture, value} <- exception.expected do
          shared = ProviderContract.fixtures()[fixture]

          refute value == {shared.events, shared.result},
                 "exception #{exception.name} equals the shared value of #{fixture}"
        end
      end
    end
  end
end
