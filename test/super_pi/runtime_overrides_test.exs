defmodule SuperPi.RuntimeOverridesTest do
  use SuperPi.DataCase, async: false

  alias SuperPi.Conversation.Locator
  alias SuperPi.Durable.Storage
  alias SuperPi.RuntimeOverrides
  alias SuperPi.TestSupport.Faults
  alias SuperPi.Testing.CommandRunner, as: FakeRunner

  defp put_env(key, value) do
    previous = Application.fetch_env(:super_pi, key)
    Application.put_env(:super_pi, key, value)

    on_exit(fn ->
      case previous do
        {:ok, v} -> Application.put_env(:super_pi, key, v)
        :error -> Application.delete_env(:super_pi, key)
      end
    end)
  end

  defp responder(text), do: fn _payload, _ctx -> {:ok, Faults.text_msg(text)} end

  defp machine_data(pid) do
    {_state, data} = :gen_statem.call(pid, :get_state)
    data
  end

  describe "guard" do
    test "a non-empty map raises unless test config allows it" do
      put_env(:allow_runtime_overrides, false)
      put_env(:runtime_overrides, %{llm_responder: responder("x")})

      assert_raise ArgumentError, ~r/only test config/, fn -> RuntimeOverrides.get() end
      assert_raise ArgumentError, ~r/only test config/, fn -> Locator.ensure_started(1, []) end
    end

    test "an empty map is fine in any environment" do
      put_env(:allow_runtime_overrides, false)
      put_env(:runtime_overrides, %{})
      assert RuntimeOverrides.get() == %{}
    end

    test "an unknown key raises" do
      put_env(:runtime_overrides, %{llm_responder_typo: responder("x")})
      assert_raise ArgumentError, ~r/unknown runtime_overrides keys/, &RuntimeOverrides.get/0
    end
  end

  describe "Locator" do
    test "ensure_started!/3 gives a new machine the configured fakes" do
      fake = responder("configured")
      put_env(:runtime_overrides, %{llm_responder: fake})
      conv = Storage.create_conversation!()

      pid = Locator.ensure_started!(conv.id, [])

      assert machine_data(pid).llm_responder == fake
    end

    test "the per-call option wins over the configured map, explicit machine options win over both" do
      configured = responder("configured")
      per_call = responder("per call")
      explicit = responder("explicit")
      put_env(:runtime_overrides, %{llm_responder: configured})

      a = Storage.create_conversation!()
      pid_a = Locator.ensure_started!(a.id, [], runtime_overrides: %{llm_responder: per_call})
      assert machine_data(pid_a).llm_responder == per_call

      b = Storage.create_conversation!()

      {:ok, pid_b} =
        Locator.ensure_started(b.id, [llm_responder: explicit],
          runtime_overrides: %{llm_responder: per_call}
        )

      assert machine_data(pid_b).llm_responder == explicit
    end
  end

  describe "command runner" do
    test "the override wins over :command_runner" do
      FakeRunner.install!()
      put_env(:runtime_overrides, %{command_runner: SuperPi.CommandRunner.Default})
      assert SuperPi.CommandRunner.impl() == SuperPi.CommandRunner.Default

      put_env(:runtime_overrides, %{})
      assert SuperPi.CommandRunner.impl() == FakeRunner
    end
  end
end
