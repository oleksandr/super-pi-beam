# Compiled only for tests, or when the host app sets `config :super_pi, :testing, true`.
if Mix.env() == :test or Application.compile_env(:super_pi, :testing, false) do
  defmodule SuperPi.Testing.Config do
    @moduledoc """
    Per-test configuration. It replaces `Application.put_env/3` and `System.put_env/2` in a test,
    so the test can run with `async: true`.

        setup do
          SuperPi.Testing.Config.put(:providers, [MyProvider])
          SuperPi.Testing.Config.delete(:default_model)
          SuperPi.Testing.Config.put_env("GEMINI_API_KEY", "test-key")
          :ok
        end

    There are two modes, chosen by the test:

    - Default. The value is an override that only this test sees: the test process and the
      processes it starts through `Task` or `start_link` (see `SuperPi.Config`). Library code
      reads it with `SuperPi.Config.get/2` and `SuperPi.Config.env/1`. A key that library code
      still reads through `Application.get_env/3` is not affected, and neither is a process that
      a supervisor started, such as a conversation machine.
    - After `SuperPi.Testing.Sandbox.checkout!/1` with `shared: true` (every test that uses
      `SuperPi.DataCase` without `async: true`). The test owns the whole node, so the value goes
      to the application environment, where a machine reads it too. It is restored when the test
      ends.

    Either way the value is gone after the test.
    """

    alias SuperPi.Config

    @doc "Sets `config :super_pi, key` for this test."
    @spec put(atom(), term()) :: :ok
    def put(key, value), do: set({:app, key}, {:ok, value})

    @doc "Makes `config :super_pi, key` behave as unset for this test."
    @spec delete(atom()) :: :ok
    def delete(key), do: set({:app, key}, :unset)

    @doc "Sets the operating-system variable `name` for this test."
    @spec put_env(String.t(), String.t()) :: :ok
    def put_env(name, value), do: set({:env, name}, {:ok, value})

    @doc "Makes the operating-system variable `name` behave as unset for this test."
    @spec delete_env(String.t()) :: :ok
    def delete_env(name), do: set({:env, name}, :unset)

    defp set(key, value) do
      if Process.get(:super_pi_sandbox_shared, false),
        do: set_global(key, value),
        else: set_local(key, value)
    end

    defp set_global({:app, key}, value) do
      previous = Application.fetch_env(:super_pi, key)

      ExUnit.Callbacks.on_exit(fn ->
        case previous do
          {:ok, v} -> Application.put_env(:super_pi, key, v)
          :error -> Application.delete_env(:super_pi, key)
        end
      end)

      case value do
        {:ok, v} -> Application.put_env(:super_pi, key, v)
        :unset -> Application.delete_env(:super_pi, key)
      end
    end

    defp set_global({:env, name}, value) do
      previous = System.get_env(name)

      ExUnit.Callbacks.on_exit(fn ->
        if previous, do: System.put_env(name, previous), else: System.delete_env(name)
      end)

      case value do
        {:ok, v} -> System.put_env(name, v)
        :unset -> System.delete_env(name)
      end
    end

    defp set_local(key, value) do
      owner = self()
      Config.init()

      if :ets.lookup(Config.table(), {owner, :cleanup}) == [] do
        :ets.insert(Config.table(), {{owner, :cleanup}, true})

        ExUnit.Callbacks.on_exit(fn -> :ets.match_delete(Config.table(), {{owner, :_}, :_}) end)
      end

      :ets.insert(Config.table(), {{owner, key}, value})
      :ok
    end
  end
end
