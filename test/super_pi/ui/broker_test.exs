defmodule SuperPi.UI.BrokerTest do
  use SuperPi.DataCase, async: false

  alias SuperPi.Durable.Storage

  describe "UI broker" do
    test "a question is cancelled when its last responder exits" do
      conv = Storage.create_conversation!()
      Phoenix.PubSub.subscribe(SuperPi.PubSub, "conversation:#{conv.id}")

      test_pid = self()

      responder =
        spawn(fn ->
          SuperPi.UI.Broker.register_responder(conv.id)
          send(test_pid, :responder_registered)
          SuperPi.Testing.Wait.hang()
        end)

      assert_receive :responder_registered, 5_000

      task =
        Task.async(fn ->
          SuperPi.UI.Broker.ask(conv.id, %{"kind" => "questionnaire", "questions" => []}, 30_000)
        end)

      assert_receive {:conversation_event, _, %{"type" => "ui_request"}}, 5_000

      {micros, result} =
        :timer.tc(fn ->
          Process.exit(responder, :kill)
          Task.await(task, 5_000)
        end)

      assert result == {:error, :cancelled}
      assert div(micros, 1000) < 2_000
      refute SuperPi.UI.Broker.responder?(conv.id)
    end
  end
end
