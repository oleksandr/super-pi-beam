# Compiled only for tests, or when the host app sets `config :super_pi, :testing, true`.
if Mix.env() == :test or Application.compile_env(:super_pi, :testing, false) do
  defmodule SuperPi.Testing.Membership do
    @moduledoc """
    Fake `SuperPi.Membership` for tests. `install!/1` makes it the configured implementation and sets
    the visible nodes; `set_nodes/1` changes them to simulate a join or a partition. The state is
    global, so tests that install it must not be `async: true`.
    """

    @behaviour SuperPi.Membership

    @doc "Installs the fake with `nodes` visible and restores the previous setting on exit."
    def install!(nodes \\ []) do
      ExUnit.Callbacks.start_supervised!(%{
        id: __MODULE__,
        start: {Agent, :start_link, [fn -> nodes end, [name: __MODULE__]]}
      })

      previous = Application.fetch_env(:super_pi, :membership)
      Application.put_env(:super_pi, :membership, __MODULE__)

      ExUnit.Callbacks.on_exit(fn ->
        case previous do
          {:ok, v} -> Application.put_env(:super_pi, :membership, v)
          :error -> Application.delete_env(:super_pi, :membership)
        end
      end)

      :ok
    end

    @doc "Sets the nodes the fake reports as visible."
    def set_nodes(nodes), do: Agent.update(__MODULE__, fn _ -> nodes end)

    @impl SuperPi.Membership
    def nodes, do: Agent.get(__MODULE__, & &1)

    @impl SuperPi.Membership
    def alive?(node) do
      name = to_string(node)
      Enum.any?(nodes(), &(to_string(&1) == name))
    end
  end
end
