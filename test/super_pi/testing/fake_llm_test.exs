defmodule SuperPi.Testing.FakeLLMTest do
  @moduledoc """
  `SuperPi.Testing.FakeLLM` through the real providers. Every wire format gets every fault. A
  fault test would pass without the fault if the server ignored it, so each test also checks
  the effect: a recorded request, an armed timer, a parked connection.
  """
  use ExUnit.Case, async: true

  alias SuperPi.AI.Providers.{Anthropic, Gemini, OpenAI}
  alias SuperPi.Testing.{Clock, FakeLLM}
  alias SuperPi.Testing.Config, as: TestConfig
  alias SuperPi.TestSupport.FakeLLMCase

  # One row per wire format: the provider that speaks it, a model that selects it, and the path
  # the provider must call.
  @formats [
    anthropic: {Anthropic, :anthropic, "claude-sonnet-5-5", "/v1/messages"},
    openai_chat: {OpenAI, :openai, "gpt-5", "/v1/chat/completions"},
    openai_responses: {OpenAI, :openai, "gpt-6-astra", "/v1/responses"},
    gemini: {Gemini, :gemini, "gemini-3-flash-preview", ":streamGenerateContent"}
  ]

  @tool_args %{"path" => "lib", "depth" => 2}

  setup do
    TestConfig.delete_env("GEMINI_API_KEY")
    TestConfig.delete_env("OPENAI_API_KEY")
    TestConfig.delete_env("ANTHROPIC_API_KEY")
    fake = FakeLLMCase.start!()
    %{fake: fake}
  end

  defp payload(model, extra \\ %{}) do
    Map.merge(
      %{
        model: model,
        system_sections: [%{"id" => "core", "content" => "You are a test agent."}],
        messages: [%{"role" => "user", "content" => [%{"type" => "text", "text" => "hello"}]}],
        tools: [%{"name" => "ls", "description" => "List a directory"}]
      },
      extra
    )
  end

  # Runs one provider call against the fake and returns what it returned.
  defp generate(fake, format, turns, extra \\ %{}) do
    {mod, provider, model, _path} = Keyword.fetch!(@formats, format)
    FakeLLMCase.point!(fake, provider)
    FakeLLM.script(fake, turns)
    mod.generate(payload(model, extra), [])
  end

  for {format, {_mod, _provider, _model, path}} <- @formats do
    describe "#{format}" do
      test "text, usage and the request path", %{fake: fake} do
        assert {:ok, msg} =
                 generate(fake, unquote(format), [
                   [{:text, "Hel"}, {:text, "lo"}, {:usage, 12, 3}]
                 ])

        assert [%{"type" => "text", "text" => "Hello"}] = msg["content"]
        assert %{"input_tokens" => 12, "output_tokens" => 3} = msg["usage"]

        assert FakeLLMCase.assert_request(fake, fn r ->
                 String.contains?(r.path, unquote(path))
               end)

        assert [%{format: unquote(format)}] = FakeLLM.requests(fake)
      end

      test "a tool call with an id, a name and complete arguments", %{fake: fake} do
        assert {:ok, msg} =
                 generate(fake, unquote(format), [
                   [{:text, "Looking."}, {:tool_call, "call_x", "ls", @tool_args}]
                 ])

        assert [
                 %{"type" => "text", "text" => "Looking."},
                 %{"type" => "tool_call", "id" => "call_x", "name" => "ls", "arguments" => args}
               ] = msg["content"]

        assert args == @tool_args
      end

      test "chunks cut at any byte give the same message", %{fake: fake} do
        {:ok, small} = FakeLLM.start_link(chunk_size: 3)
        turns = [[{:text, "Hello"}, {:tool_call, "ls", @tool_args}, {:usage, 4, 2}]]

        assert {:ok, whole} = generate(fake, unquote(format), turns)
        assert {:ok, cut} = generate(small, unquote(format), turns)
        assert cut["content"] == whole["content"]
        assert cut["usage"] == whole["usage"]
      end

      test "the status steps", %{fake: fake} do
        statuses = [429, 500, 502, 503, 529]

        turns =
          Enum.map(statuses, fn
            429 -> [{:status, 429, retry_after: 7}]
            status -> [{:status, status, message: "upstream #{status}"}]
          end)

        {mod, provider, model, _path} = Keyword.fetch!(@formats, unquote(format))
        FakeLLMCase.point!(fake, provider)
        FakeLLM.script(fake, turns)

        for status <- statuses do
          assert_status_result(unquote(format), status, mod.generate(payload(model), []))
        end

        # Every status was served, in order.
        assert Enum.map(FakeLLM.requests(fake), & &1.seq) == [1, 2, 3, 4, 5]
      end

      test "a stream error event", %{fake: fake} do
        assert_overloaded_event(
          unquote(format),
          generate(fake, unquote(format), [[{:text, "x"}, {:stream_error, :overloaded}]])
        )

        assert {:error, _} = generate(fake, unquote(format), [[{:stream_error, :invalid}]])
        assert length(FakeLLM.requests(fake)) == 2
      end

      test "a stream with no terminal event is a retry", %{fake: fake} do
        assert {:retry_after, 2_000} =
                 generate(fake, unquote(format), [[{:text, "cut"}, :truncate]])

        assert length(FakeLLM.requests(fake)) == 1
      end

      test "a dropped connection is a retry and never a message", %{fake: fake} do
        result = generate(fake, unquote(format), [[{:text, "part"}, :drop]])
        assert {:retry_after, 2_000} = result
        assert length(FakeLLM.requests(fake)) == 1
      end

      test "a delay waits for the virtual clock", %{fake: fake} do
        {:ok, _clock} = Clock.start()
        {mod, provider, model, _path} = Keyword.fetch!(@formats, unquote(format))
        FakeLLMCase.point!(fake, provider)
        FakeLLM.script(fake, [[{:text, "a"}, {:delay, 60_000}, {:text, "b"}]])

        me = self()
        on_delta = fn ev -> send(me, {:delta, ev}) end
        task = Task.async(fn -> mod.generate(payload(model), on_delta: on_delta) end)

        assert_receive {:fake_llm, :delay, 60_000}
        assert_receive {:delta, {:text_delta, %{delta: "a"}}}
        assert Clock.pending_timers() == 1
        assert Task.yield(task, 0) == nil
        refute_received {:delta, {:text_delta, %{delta: "b"}}}

        Clock.advance(60_000)
        assert {:ok, %{"content" => [%{"text" => "ab"}]}} = Task.await(task)
      end

      test "a hang holds the connection until release", %{fake: fake} do
        {mod, provider, model, _path} = Keyword.fetch!(@formats, unquote(format))
        FakeLLMCase.point!(fake, provider)
        FakeLLM.script(fake, [[{:text, "a"}, :hang, {:text, "b"}]])

        task = Task.async(fn -> mod.generate(payload(model), []) end)

        assert_receive {:fake_llm, :hang}
        assert Task.yield(task, 0) == nil
        assert FakeLLM.release(fake) == 1
        assert {:ok, %{"content" => [%{"text" => "ab"}]}} = Task.await(task)
      end

      test "a match step answers by request content", %{fake: fake} do
        answer = fn request ->
          if inspect(request.body) =~ "ping", do: [{:text, "pong"}], else: [{:text, "other"}]
        end

        turns = [[{:match, answer}], [{:match, answer}]]

        ping = %{
          messages: [%{"role" => "user", "content" => [%{"type" => "text", "text" => "ping"}]}]
        }

        assert {:ok, %{"content" => [%{"text" => "pong"}]}} =
                 generate(fake, unquote(format), turns, ping)

        {mod, _, model, _} = Keyword.fetch!(@formats, unquote(format))
        assert {:ok, %{"content" => [%{"text" => "other"}]}} = mod.generate(payload(model), [])
      end
    end
  end

  describe "scripts" do
    test "a tag in the system prompt selects the script, and requests are recorded per tag", %{
      fake: fake
    } do
      FakeLLMCase.point!(fake, :anthropic)
      FakeLLM.script(fake, "alpha", [[{:text, "from alpha"}]])
      FakeLLM.script(fake, "beta", [[{:text, "from beta"}]])

      for tag <- ["beta", "alpha"] do
        sections = [%{"id" => "core", "content" => "Persona. fake-llm:#{tag}"}]
        model = "claude-sonnet-5-5"
        assert {:ok, msg} = Anthropic.generate(payload(model, %{system_sections: sections}), [])
        assert [%{"text" => "from " <> ^tag}] = msg["content"]
      end

      assert [%{tag: "alpha"}] = FakeLLM.requests(fake, :alpha)
      assert [%{tag: "beta"}] = FakeLLM.requests(fake, "beta")
    end

    test "an unknown tag and an empty script are HTTP 500, which a provider retries", %{
      fake: fake
    } do
      FakeLLMCase.point!(fake, :anthropic)
      FakeLLM.script(fake, "one", [[{:text, "x"}]])
      model = "claude-sonnet-5-5"

      tagged = fn tag ->
        payload(model, %{system_sections: [%{"content" => "fake-llm:#{tag}"}]})
      end

      assert {:ok, _} = Anthropic.generate(tagged.("one"), [])

      # The provider retries a 500, so the status and the message are read off the wire.
      raw = fn tag ->
        url = SuperPi.Config.get(:anthropic_base_url) <> "/v1/messages"

        response =
          Req.post!(url,
            json: %{"system" => "fake-llm:#{tag}", "messages" => []},
            headers: [{"x-api-key", "k"}],
            retry: false
          )

        {response.status, Jason.decode!(response.body)["error"]["message"]}
      end

      assert {500, "fake-llm: script one has no turn left"} = raw.("one")
      assert {500, "fake-llm: no script for tag nope"} = raw.("nope")

      assert {:retry_after, 2_000} = Anthropic.generate(tagged.("one"), [])
      assert {:retry_after, 2_000} = Anthropic.generate(tagged.("nope"), [])

      assert length(FakeLLM.requests(fake)) == 5
    end

    test "assert_request matches by path, tag and a subset of the body", %{fake: fake} do
      FakeLLMCase.point!(fake, :anthropic)
      FakeLLM.script(fake, [[{:text, "x"}]])
      assert {:ok, _} = Anthropic.generate(payload("claude-sonnet-5-5"), [])

      assert %{seq: 1} = FakeLLMCase.assert_request(fake, path: "/v1/messages", tag: nil)
      FakeLLMCase.assert_request(fake, body: %{"model" => "claude-sonnet-5-5", "stream" => true})
      FakeLLMCase.refute_request(fake, body: %{"model" => "gpt-5"})
      assert_receive {:fake_llm, :request, %{seq: 1}}

      assert_raise ExUnit.AssertionError, ~r/no recorded request matches/, fn ->
        FakeLLMCase.assert_request(fake, path: "/v1/other")
      end
    end

    test "{:raw, chunks} sends the bytes as the whole body", %{fake: fake} do
      events = [
        %{
          "id" => "c",
          "object" => "chat.completion.chunk",
          "choices" => [%{"index" => 0, "delta" => %{"content" => "raw"}}]
        },
        %{
          "id" => "c",
          "object" => "chat.completion.chunk",
          "choices" => [%{"index" => 0, "delta" => %{}, "finish_reason" => "stop"}]
        },
        :done
      ]

      assert {:ok, %{"content" => [%{"text" => "raw"}]}} =
               generate(fake, :openai_chat, [[{:raw, FakeLLM.sse(events, 5)}]])
    end
  end

  # What every provider makes of an HTTP error status (`SuperPi.AI.Retry`). 429 honors the
  # `retry-after` header as a minimum. The 5xx statuses retry with the backoff ceiling of the first
  # retry, 2 s, because the test run has no jitter.
  defp assert_status_result(_format, 429, result), do: assert({:retry_after, 7_000} = result)
  defp assert_status_result(_format, _status, result), do: assert({:retry_after, 2_000} = result)

  # An overloaded error event is a retry for every provider.
  defp assert_overloaded_event(_format, result), do: assert({:retry_after, 2_000} = result)
end
