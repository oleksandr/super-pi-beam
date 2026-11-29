defmodule SuperPi.CodeMode.JournalTest do
  use SuperPi.DataCase, async: false

  alias SuperPi.CodeMode.Journal

  setup do
    SuperPi.Tools.ensure_catalog_ets!()
    :ok
  end

  defp attempt(fun) do
    {:ok, fun.()}
  rescue
    e -> {:raised, e}
  end

  describe "CodeMode.Journal replay" do
    test "same call index with different args does not return the cached result" do
      task_id = 4_001

      {:executed, _} =
        Journal.execute_journaled_tool(task_id, 0, "read", %{"path" => "a"}, fn _, _ -> "A" end)

      result =
        Journal.execute_journaled_tool(task_id, 0, "read", %{"path" => "b"}, fn _, _ -> "B" end)

      assert result == {:executed, "B"},
             "got stale cached result for different args: #{inspect(result)}"
    end

    test "a tool-name mismatch at a recorded index is not silently overwritten" do
      task_id = 4_002
      {:executed, _} = Journal.execute_journaled_tool(task_id, 0, "read", %{}, fn _, _ -> "R" end)

      result =
        attempt(fn ->
          Journal.execute_journaled_tool(task_id, 0, "write", %{}, fn _, _ -> "W" end)
        end)

      refute match?({:ok, {:executed, _}}, result),
             "journal diverged from the recorded script but silently re-executed and overwrote the step"
    end

    test "a replayed result equals the fresh result (JSON round trip after restart)" do
      task_id = 4_003
      fresh_value = %{status: :ok, items: [1, 2]}

      {:executed, fresh} =
        Journal.execute_journaled_tool(task_id, 0, "t", %{}, fn _, _ -> fresh_value end)

      # Simulate a node restart: the ETS cache is gone, the DB copy is JSON.
      :ets.delete_all_objects(:super_pi_doc_cache)

      {:replayed, replayed} =
        Journal.execute_journaled_tool(task_id, 0, "t", %{}, fn _, _ -> flunk("re-executed") end)

      assert fresh == replayed,
             "fresh #{inspect(fresh)} differs from replayed #{inspect(replayed)}"
    end

    test "a non-JSON result does not crash after the side effect already ran" do
      task_id = 4_004

      result =
        attempt(fn ->
          Journal.execute_journaled_tool(task_id, 0, "t", %{}, fn _, _ ->
            {:ok, "tuple result"}
          end)
        end)

      assert match?({:ok, {:executed, _}}, result),
             "journal write raised after the tool ran, so a retry re-executes the side effect: #{inspect(result)}"
    end
  end
end
