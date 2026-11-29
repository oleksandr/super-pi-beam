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
end
