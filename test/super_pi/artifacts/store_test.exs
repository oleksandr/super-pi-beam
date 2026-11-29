defmodule SuperPi.Artifacts.StoreTest do
  use ExUnit.Case, async: true

  alias SuperPi.Artifacts.Store

  test "declares put, get, list and delete" do
    assert Enum.sort(Store.behaviour_info(:callbacks)) ==
             [delete: 2, get: 2, list: 1, put: 4]
  end

  test "the repo-backed store implements every callback" do
    impl = SuperPi.Artifacts.Ecto
    Code.ensure_loaded!(impl)

    assert Store in (impl.module_info(:attributes)
                     |> Keyword.get_values(:behaviour)
                     |> List.flatten())

    for {name, arity} <- Store.behaviour_info(:callbacks) do
      assert function_exported?(impl, name, arity), "#{inspect(impl)}.#{name}/#{arity}"
    end
  end

  describe "a hand-written backend, as a deployment would add one" do
    defmodule MemoryStore do
      @behaviour SuperPi.Artifacts.Store

      def start, do: Agent.start_link(fn -> %{} end, name: __MODULE__)

      @impl true
      def put(conv, name, data, type) do
        Agent.update(__MODULE__, &Map.put(&1, {conv, name}, {data, type}))
        {:ok, %{name: name, size: byte_size(data)}}
      end

      @impl true
      def get(conv, name) do
        case Agent.get(__MODULE__, &Map.get(&1, {conv, name})) do
          nil -> {:error, :not_found}
          {data, type} -> {:ok, %{data: data, content_type: type, size: byte_size(data)}}
        end
      end

      @impl true
      def list(conv) do
        __MODULE__
        |> Agent.get(& &1)
        |> Enum.filter(fn {{c, _}, _} -> c == conv end)
        |> Enum.map(fn {{_, name}, {data, type}} ->
          %{name: name, size: byte_size(data), content_type: type}
        end)
      end

      @impl true
      def delete(conv, name) do
        Agent.update(__MODULE__, &Map.delete(&1, {conv, name}))
      end
    end

    test "follows the contract of the callbacks" do
      start_supervised!(%{id: :store, start: {MemoryStore, :start, []}})

      assert {:ok, %{name: "a.txt", size: 3}} = MemoryStore.put(1, "a.txt", "abc", "text/plain")

      assert {:ok, %{data: "abc", content_type: "text/plain", size: 3}} =
               MemoryStore.get(1, "a.txt")

      assert {:error, :not_found} = MemoryStore.get(2, "a.txt")
      assert [%{name: "a.txt", size: 3, content_type: "text/plain"}] = MemoryStore.list(1)
      assert :ok = MemoryStore.delete(1, "a.txt")
      assert MemoryStore.list(1) == []
    end
  end
end
