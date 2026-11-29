defmodule SuperPi.Config do
  @moduledoc """
  The one place that reads `config :super_pi` values and operating-system variables that tests
  change.

  `get/2` is `Application.get_env(:super_pi, key, default)` and `env/1` is `System.get_env/1`. In
  a test build a test can override either for itself (`SuperPi.Testing.Config`). The override
  covers the test process and the processes it starts with `Task` or `start_link`: the lookup
  checks the calling process, then its `$callers`, then its `$ancestors`. A process that has no
  such link to the test, for example a machine that a supervisor starts, reads the real value.

  That is what lets a test change a setting and still run with `async: true`: no test writes the
  global application environment. Outside tests the overlay is not compiled and both functions
  read the global value.
  """

  @overlay Mix.env() == :test or Application.compile_env(:super_pi, :testing, false)
  @table :super_pi_test_config

  @doc false
  @spec table() :: atom()
  def table, do: @table

  @doc """
  Creates the table of test overrides. Called once at application start. It does nothing outside
  test builds.
  """
  @spec init() :: :ok
  if @overlay do
    def init do
      if :ets.whereis(@table) == :undefined do
        :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
      end

      :ok
    end
  else
    def init, do: :ok
  end

  @doc "The value of `config :super_pi, key`, or `default`."
  @spec get(atom(), term()) :: term()
  if @overlay do
    def get(key, default \\ nil) do
      case override({:app, key}) do
        :unset -> default
        {:ok, value} -> value
        :error -> Application.get_env(:super_pi, key, default)
      end
    end
  else
    def get(key, default \\ nil), do: Application.get_env(:super_pi, key, default)
  end

  @doc "The value of the operating-system variable `name`, or `nil`."
  @spec env(String.t()) :: String.t() | nil
  if @overlay do
    def env(name) do
      case override({:env, name}) do
        :unset -> nil
        {:ok, value} -> value
        :error -> System.get_env(name)
      end
    end
  else
    def env(name), do: System.get_env(name)
  end

  if @overlay do
    defp override(key) do
      if :ets.whereis(@table) == :undefined do
        :error
      else
        callers = Process.get(:"$callers", [])
        ancestors = Process.get(:"$ancestors", [])

        Enum.find_value([self() | callers ++ ancestors], :error, &owner_value(&1, key))
      end
    end

    defp owner_value(pid, key) when is_pid(pid) do
      case :ets.lookup(@table, {pid, key}) do
        [{_, value}] -> value
        [] -> nil
      end
    end

    defp owner_value(name, key) when is_atom(name) do
      case Process.whereis(name) do
        nil -> nil
        pid -> owner_value(pid, key)
      end
    end

    defp owner_value(_other, _key), do: nil
  end
end
