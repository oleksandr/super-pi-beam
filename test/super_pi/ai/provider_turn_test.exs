defmodule SuperPi.AI.ProviderTurnTest do
  @moduledoc """
  A whole conversation turn through the Anthropic and OpenAI providers: the model asks for a tool,
  the machine runs it, and the second request carries the result. The server is local and replays
  the documented stream formats.
  """
  use SuperPi.DataCase, async: false

  alias SuperPi.Conversation.Machine
  alias SuperPi.Durable.Storage
  alias SuperPi.Testing.FakeLLM
  alias SuperPi.TestSupport.FakeLLMCase

  setup do
    # `point!/2` saves the provider keys and puts them back when the test exits.
    %{fake: FakeLLMCase.start!()}
  end

  defp run_turn(model, tools) do
    conv =
      Storage.create_conversation!(
        agent: %{"model" => model, "tools" => tools, "executionMode" => "auto"}
      )

    {:ok, pid} = Machine.start_link(conversation_id: conv.id, extensions: [])
    {pid, conv}
  end

  test "Anthropic: tool use, tool execution, final answer", %{fake: fake} do
    FakeLLMCase.point!(fake, :anthropic)

    FakeLLM.script(fake, [
      [{:tool_call, "toolu_1", "ls", %{"path" => "lib"}}],
      [{:text, "There is a lib directory."}]
    ])

    {pid, _conv} =
      run_turn("claude-sonnet-5-5", [%{"name" => "ls", "description" => "List a directory"}])

    assert {:ok, msg} = Machine.submit(pid, "what is in lib?", timeout: 30_000)
    assert [%{"type" => "text", "text" => "There is a lib directory."}] = msg["content"]

    assert [%{body: first}, %{body: second}] = FakeLLM.requests(fake)
    assert first["tools"] |> Enum.map(& &1["name"]) == ["ls"]

    # The second request has the assistant's tool_use and the tool_result for the same id.
    assert [
             _user,
             %{
               "role" => "assistant",
               "content" => [%{"type" => "tool_use", "id" => "toolu_1", "name" => "ls"}]
             },
             %{
               "role" => "user",
               "content" => [
                 %{"type" => "tool_result", "tool_use_id" => "toolu_1", "content" => result}
               ]
             }
           ] =
             second["messages"]

    assert result =~ "super_pi"
  end

  test "OpenAI: tool call, tool execution, final answer", %{fake: fake} do
    FakeLLMCase.point!(fake, :openai)

    FakeLLM.script(fake, [
      [{:tool_call, "call_7", "ls", %{"path" => "lib"}}, {:usage, 9, 4}],
      [{:text, "Found lib."}, {:usage, 30, 3}]
    ])

    {pid, conv} = run_turn("gpt-5", [%{"name" => "ls", "description" => "List a directory"}])
    assert {:ok, msg} = Machine.submit(pid, "what is in lib?", timeout: 30_000)
    assert [%{"type" => "text", "text" => "Found lib."}] = msg["content"]

    assert [_, %{body: %{"messages" => messages}}] = FakeLLM.requests(fake)

    assert %{"role" => "tool", "tool_call_id" => "call_7"} =
             Enum.find(messages, &(&1["role"] == "tool"))

    assert %{"role" => "assistant", "tool_calls" => [%{"id" => "call_7"}]} =
             Enum.find(messages, &(&1["role"] == "assistant"))

    # Token usage reached the durable usage document.
    usage = SuperPi.Durable.Doc.snapshot("conversation", conv.id, "pi.usage")
    assert usage["inputTokens"] == 39
    assert usage["outputTokens"] == 7
  end

  test "a rejected key ends the turn with the provider's message", %{fake: fake} do
    FakeLLMCase.point!(fake, :anthropic)

    FakeLLM.script(fake, [
      [{:status, 401, body: Jason.encode!(%{"error" => %{"message" => "invalid x-api-key"}})}]
    ])

    {pid, _} = run_turn("claude-sonnet-5-5", [])
    assert {:error, message} = Machine.submit(pid, "hi", timeout: 30_000)
    assert inspect(message) =~ "invalid x-api-key"
  end

  test "a rate limit becomes a backoff, and the turn finishes on the retry", %{fake: fake} do
    FakeLLMCase.point!(fake, :anthropic)

    FakeLLM.script(fake, [
      [{:status, 429, retry_after: 0, body: "{}"}],
      [{:text, "after the wait"}]
    ])

    {pid, _} = run_turn("claude-sonnet-5-5", [])

    assert {:ok, %{"content" => [%{"text" => "after the wait"}]}} =
             Machine.submit(pid, "hi", timeout: 30_000)

    assert length(FakeLLM.requests(fake)) == 2
  end

  describe "R7: retry policy of the machine" do
    alias SuperPi.Testing.{Clock, Wait}

    setup do
      Process.flag(:trap_exit, true)
      :ok
    end

    defp put_env(key, value) do
      previous = Application.fetch_env(:super_pi, key)
      Application.put_env(:super_pi, key, value)

      on_exit(fn ->
        case previous do
          {:ok, old} -> Application.put_env(:super_pi, key, old)
          :error -> Application.delete_env(:super_pi, key)
        end
      end)
    end

    test "R7: the backoff grows between consecutive rate limits", %{fake: fake} do
      # The ceiling doubles per retry (2 s, 4 s). The seed fixes the jitter. `global: true` serves
      # the model task, which runs outside the test's process tree.
      SuperPi.Testing.Id.install(3, global: true)
      FakeLLMCase.point!(fake, :anthropic)
      FakeLLM.script(fake, [[{:status, 429, body: "{}"}], [{:status, 429, body: "{}"}]])

      {pid, conv} = run_turn("claude-sonnet-5-5", [])
      Wait.subscribe(conv.id)
      submit = Task.async(fn -> Machine.safe_submit(pid, "hi", timeout: 30_000) end)

      first = Wait.await_event({:conversation, conv.id, "stream_reset"}, timeout: 5_000)
      second = Wait.await_event({:conversation, conv.id, "stream_reset"}, timeout: 10_000)

      Machine.cancel(pid)
      Task.shutdown(submit, :brutal_kill)

      assert second["retry_in_ms"] > first["retry_in_ms"],
             "R7: the backoff is a fixed #{first["retry_in_ms"]} ms, then " <>
               "#{second["retry_in_ms"]} ms, without exponential growth"
    end

    test "R7: a hung connection ends the turn at the call deadline", %{fake: fake} do
      {:ok, _clock} = Clock.start()
      put_env(:llm_call_deadline_ms, 5_000)
      FakeLLMCase.point!(fake, :anthropic)
      FakeLLM.script(fake, [[:hang]])

      {pid, _conv} = run_turn("claude-sonnet-5-5", [])
      submit = Task.async(fn -> Machine.safe_submit(pid, "hi", timeout: 30_000) end)

      # The fake holds the connection. The idle `receive_timeout` of 120 s is real time, so only the
      # deadline on the virtual clock can end the call.
      assert_receive {:fake_llm, :hang}, 5_000
      Clock.advance(5_000)

      assert {:error, message} = Task.await(submit, 10_000)
      assert message =~ "deadline of 5000 ms"
    end

    test "R7: the retry count is in the task state while the turn sleeps", %{fake: fake} do
      FakeLLMCase.point!(fake, :anthropic)
      FakeLLM.script(fake, [[{:status, 503, message: "down"}], [:hang]])

      {pid, conv} = run_turn("claude-sonnet-5-5", [])
      submit = Task.async(fn -> Machine.safe_submit(pid, "hi", timeout: 30_000) end)
      Wait.await_state(pid, :sleeping_backoff)

      assert [%{status: "sleeping", phase: "backoff", state: %{"llm_retries" => 1}}] =
               Repo.all(
                 from(t in SuperPi.Durable.Schemas.Task, where: t.conversation_id == ^conv.id)
               )

      Machine.cancel(pid)
      Task.shutdown(submit, :brutal_kill)
    end

    test "R7: each retryable class retries, and the turn then finishes", %{fake: fake} do
      put_env(:llm_retry_base_ms, 5)
      FakeLLMCase.point!(fake, :anthropic)

      # Three failures, then the answer. The turn allows 3 retries, so the classes are spread over
      # three turns.
      scripts = [
        [[{:status, 408}], [{:status, 409}], [{:status, 500}]],
        [[{:status, 502}], [{:status, 503}], [{:status, 504}]],
        [[{:status, 529}], [{:text, "part"}, :drop], [{:text, "cut"}, :truncate]]
      ]

      for failures <- scripts do
        FakeLLM.script(fake, failures ++ [[{:text, "done"}]])
        before = length(FakeLLM.requests(fake))

        {pid, _conv} = run_turn("claude-sonnet-5-5", [])

        assert {:ok, %{"content" => [%{"text" => "done"}]}} =
                 Machine.submit(pid, "hi", timeout: 30_000)

        assert length(FakeLLM.requests(fake)) - before == 4
      end
    end

    test "R7: the turn fails after the cap of retries", %{fake: fake} do
      put_env(:llm_retry_base_ms, 5)
      FakeLLMCase.point!(fake, :anthropic)
      FakeLLM.script(fake, List.duplicate([{:status, 503, body: "{}"}], 5))

      {pid, _conv} = run_turn("claude-sonnet-5-5", [])
      assert {:error, :llm_retries_exhausted} = Machine.submit(pid, "hi", timeout: 30_000)

      # The first call and 3 retries.
      assert length(FakeLLM.requests(fake)) == 4
    end

    test "R7: a stream that never ends the turn at a deadline", %{fake: fake} do
      {:ok, _clock} = Clock.start()
      FakeLLMCase.point!(fake, :anthropic)

      # One chunk a minute for 40 virtual minutes. Each gap is far below the idle timeout of a read.
      minute = [{:text, "tick "}, {:delay, 60_000}]
      FakeLLM.script(fake, [List.flatten(List.duplicate(minute, 40)) ++ [{:text, "end"}]])

      {pid, _conv} = run_turn("claude-sonnet-5-5", [])
      submit = Task.async(fn -> Machine.safe_submit(pid, "hi", timeout: 60_000) end)

      minutes =
        Enum.reduce_while(1..40, 0, fn n, _acc ->
          receive do
            {:fake_llm, :delay, 60_000} ->
              Clock.advance(60_000)
              {:cont, n}
          after
            1_000 -> {:halt, n - 1}
          end
        end)

      result = Task.await(submit, 30_000)

      assert match?({:error, _}, result),
             "R7: a stream that sent a chunk every minute for #{minutes} virtual minutes was " <>
               "never cut: the only bound is the idle receive_timeout of each read, so the " <>
               "machine stayed in :streaming_llm until the model ended (got #{inspect(result, limit: 3)})"
    end
  end
end
