defmodule SuperPi.DataCase do
  use ExUnit.CaseTemplate

  using do
    quote do
      alias SuperPi.Repo
      import Ecto
      import Ecto.Changeset
      import Ecto.Query
      import SuperPi.DataCase
    end
  end

  setup tags do
    SuperPi.DataCase.setup_sandbox(tags)

    on_exit(fn ->
      SuperPi.DataCase.await_quiet()
      SuperPi.DataCase.stop_leaked_machines()
    end)

    :ok
  end

  @doc """
  Waits, for at most about 3 seconds, until no tool task runs and every machine is idle.

  A machine or task that is killed in the middle of a write leaves the SQLite connection with a
  stale snapshot, and the next test's first write fails with "Database busy". One that outlives
  its sandbox owner commits outside the sandbox.
  """
  def await_quiet do
    settle(fn -> Task.Supervisor.children(SuperPi.ToolTaskSupervisor) == [] end, 2_000)
    settle(&all_idle?/0, 1_000)
  end

  defp all_idle? do
    not Enum.any?(SuperPi.Conversation.Locator.all(), fn {_id, pid} ->
      try do
        {state, _} = :gen_statem.call(pid, :get_state, 500)
        state != :idle
      catch
        :exit, _ -> false
      end
    end)
  end

  # A cleanup must not fail a test that already passed, so a missed deadline is not an error.
  defp settle(condition, timeout) do
    SuperPi.Testing.Wait.eventually(condition, timeout: timeout, interval: 20)
    :ok
  rescue
    ExUnit.AssertionError -> :ok
  end

  @doc """
  Conversation ids restart at 1 in every sandboxed test, so a machine that outlives its
  test (started from a Task or an unlinked caller) collides with the next test's machine.
  """
  def stop_leaked_machines do
    # Terminate through the supervisors. Killing a supervised machine would make Horde restart it
    # (restart: :transient) after the test, when its sandbox connection is gone.
    Enum.each(SuperPi.Conversation.Locator.all(), fn {_id, pid} ->
      with {:error, :not_found} <-
             Horde.DynamicSupervisor.terminate_child(SuperPi.MachineSupervisor, pid),
           {:error, :not_found} <-
             DynamicSupervisor.terminate_child(SuperPi.LocalMachineSupervisor, pid) do
        Process.exit(pid, :kill)
      end
    end)
  end

  def setup_sandbox(tags) do
    stop_leaked_machines()
    settle(fn -> SuperPi.Conversation.Locator.all() == [] end, 2_000)

    repo = SuperPi.Repo.active_repo()
    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(repo, shared: not tags[:async])
    if repo == SuperPi.Repo.SQLite, do: Ecto.Adapters.SQL.query!(repo, "PRAGMA foreign_keys = ON")
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(pid) end)
    :ets.delete_all_objects(:super_pi_doc_cache)
    :ets.delete_all_objects(:super_pi_deferred_pending)
  end
end
