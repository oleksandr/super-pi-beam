defmodule SuperPi.UI.BrokerTest do
  use SuperPi.DataCase, async: true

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

    test "a response to a request whose asker is down is unknown, before :pg drops the asker" do
      request_id = "ui-0-dead-asker"
      scope = SuperPi.UI.Broker.scope()
      asker = spawn(fn -> SuperPi.Testing.Wait.hang() end)
      :ok = :pg.join(scope, {:ui_pending, request_id}, asker)
      assert SuperPi.UI.Broker.conversation_of(request_id) == 0

      # Hold the :pg server so it cannot process the DOWN: the dead asker stays listed.
      pg = Process.whereis(scope)
      :sys.suspend(pg)

      try do
        ref = Process.monitor(asker)
        Process.exit(asker, :kill)
        assert_receive {:DOWN, ^ref, :process, ^asker, :killed}, 5_000
        assert asker in :pg.get_members(scope, {:ui_pending, request_id})

        assert {:error, :unknown_request} = SuperPi.UI.Broker.respond(request_id, "x")
        assert SuperPi.UI.Broker.conversation_of(request_id) == nil
      after
        :sys.resume(pg)
      end
    end
  end
end
