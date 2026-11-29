defmodule SuperPi.TUI.OwlTest do
  use SuperPi.DataCase, async: false

  alias SuperPi.Conversation.Machine
  alias SuperPi.Durable.Storage
  alias SuperPi.TUI.Owl, as: OwlTUI

  setup do
    SuperPi.Tools.ensure_catalog_ets!()
    :ok
  end

  defp attempt(fun) do
    {:ok, fun.()}
  rescue
    e -> {:raised, e}
  end

  defmodule HandleAll do
    use SuperPi.Extension

    @impl true
    def on_input(_text, _ctx), do: :handled
  end

  defmodule CancelCompact do
    use SuperPi.Extension

    @impl true
    def before_compact(_req, _ctx), do: :cancel
  end

  defp machine(opts) do
    conv = Storage.create_conversation!()
    {:ok, pid} = Machine.start_link([conversation_id: conv.id] ++ opts)
    {conv.id, pid}
  end

  describe "handle_line" do
    test "/compact cancelled by an extension does not crash" do
      {conv_id, pid} = machine(extensions: [CancelCompact])
      assert {:ok, out} = attempt(fn -> OwlTUI.handle_line(conv_id, pid, "/compact") end)
      assert is_binary(out)
    end

    test "input handled by an extension does not crash" do
      {conv_id, pid} = machine(extensions: [HandleAll])
      assert {:ok, out} = attempt(fn -> OwlTUI.handle_line(conv_id, pid, "hello") end)
      assert is_binary(out)
    end

    test "a failing responder returns an error line instead of crashing" do
      {conv_id, pid} = machine(llm_responder: fn _payload, _ctx -> {:error, :boom} end)
      assert {:ok, out} = attempt(fn -> OwlTUI.handle_line(conv_id, pid, "hello") end)
      assert is_binary(out)
    end

    test "assistant message with string content renders" do
      assert {:ok, out} =
               attempt(fn ->
                 OwlTUI.render_assistant_message(%{"role" => "assistant", "content" => "hi"})
               end)

      assert out =~ "hi"
    end

    test "/quit is handled locally and not sent to the LLM" do
      {conv_id, pid} = machine([])
      out = OwlTUI.handle_line(conv_id, pid, "/quit")
      refute out =~ "Echo: /quit", "documented /quit falls through to the model"
    end

    test "/fork is handled locally and not sent to the LLM" do
      {conv_id, pid} = machine([])
      out = OwlTUI.handle_line(conv_id, pid, "/fork")
      refute out =~ "Echo: /fork", "documented /fork falls through to the model"
    end
  end
end
