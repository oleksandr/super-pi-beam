# Compiled only for tests, or when the host app sets `config :super_pi, :testing, true`.
if Mix.env() == :test or Application.compile_env(:super_pi, :testing, false) do
  defmodule SuperPi.Testing.Sandbox do
    @moduledoc """
    Database isolation for a test that runs conversation machines.

    `checkout!/1` gives the test an Ecto sandbox connection and clears the caches that outlive a
    test. The repo must use `pool: Ecto.Adapters.SQL.Sandbox` in the test environment, and
    `Ecto.Adapters.SQL.Sandbox.mode(SuperPi.Repo.active_repo(), :manual)` must run once in
    `test_helper.exs`.

    A machine is started by a supervisor, outside the test process. Conversation ids restart at 1
    in every sandboxed test, so a machine that outlives its test collides with the next test's
    machine. `checkout!/1` stops those, and registers an `on_exit` that waits for the system to
    settle first.
    """

    alias SuperPi.Conversation.Locator
    alias SuperPi.Testing.Sandbox.WriterLock
    alias SuperPi.Testing.Wait

    @doc """
    Starts the sandbox owner for the calling test and registers the cleanup.

    Options: `:shared` (default `true`) lets processes outside the test, such as machines, use the
    connection. `:invariants` (default `false`, needs `:shared`) runs
    `SuperPi.Testing.Invariants.assert_invariants!/0` when the test ends, after the machines
    stopped. A violation fails the test. Call it from `setup` or from the test.

    A shared checkout owns the whole node, so it stops every machine first. A checkout with
    `shared: false` (`async: true` in `SuperPi.DataCase`) owns only its connection and touches no
    machine of another test. Only the test process and the processes it starts with `Task` can use
    that connection, so such a test must not start a conversation machine.

    Tests of this kind run one at a time. SQLite has one writer, and a sandbox transaction that
    writes holds the write lock until the test ends, so a second connection that writes fails at
    once with "Database busy". PostgreSQL has the same bottleneck: every commit locks the global
    `seq` row until the transaction ends, and a waiting query would hit the query timeout. So a
    `shared: false` checkout takes a node-wide queue lock first. These tests still run beside the
    async tests that do not use the database.
    """
    @spec checkout!(keyword()) :: :ok
    def checkout!(opts \\ []) do
      shared? = Keyword.get(opts, :shared, true)
      # `SuperPi.Testing.Config` reads this to choose between a global and a per-test value.
      Process.put(:super_pi_sandbox_shared, shared?)

      if shared? do
        stop_leaked_machines()
        settle(fn -> Locator.all() == [] end, 2_000)
      end

      repo = SuperPi.Repo.active_repo()
      lock = if not shared?, do: WriterLock.acquire()

      owner =
        try do
          owner = Ecto.Adapters.SQL.Sandbox.start_owner!(repo, shared: shared?)

          if repo == SuperPi.Repo.SQLite,
            do: Ecto.Adapters.SQL.query!(repo, "PRAGMA foreign_keys = ON")

          owner
        rescue
          error ->
            WriterLock.release(lock)
            reraise error, __STACKTRACE__
        end

      check? = Keyword.get(opts, :invariants, false) and shared?

      ExUnit.Callbacks.on_exit(fn ->
        try do
          if shared? do
            await_quiet()
            stop_leaked_machines()
          end

          try do
            if check?, do: check_invariants()
          after
            # SQLite hands out the same ids again after a rollback, so this test's cached rows go
            # before the rollback lets the next writer in.
            :ets.delete_all_objects(:super_pi_doc_cache)
            Ecto.Adapters.SQL.Sandbox.stop_owner(owner)
          end
        after
          WriterLock.release(lock)
        end
      end)

      :ets.delete_all_objects(:super_pi_doc_cache)
      if shared?, do: :ets.delete_all_objects(:super_pi_deferred_pending)
      :ok
    end

    @doc """
    Waits, for at most about 3 seconds, until no tool task runs and every machine is idle.

    A machine or task that is killed in the middle of a write leaves the SQLite connection with a
    stale snapshot, and the next test's first write fails with "Database busy". One that outlives
    its sandbox owner commits outside the sandbox.
    """
    @spec await_quiet() :: :ok
    def await_quiet do
      settle(fn -> Task.Supervisor.children(SuperPi.ToolTaskSupervisor) == [] end, 2_000)
      settle(&all_idle?/0, 1_000)
    end

    @doc """
    Stops every conversation machine of this node. It goes through the supervisors: killing a
    supervised machine would make Horde restart it (`restart: :transient`) after the test, when its
    sandbox connection is gone.
    """
    @spec stop_leaked_machines() :: :ok
    def stop_leaked_machines do
      Enum.each(Locator.all(), fn {_id, pid} ->
        with {:error, :not_found} <-
               Horde.DynamicSupervisor.terminate_child(SuperPi.MachineSupervisor, pid),
             {:error, :not_found} <-
               DynamicSupervisor.terminate_child(SuperPi.LocalMachineSupervisor, pid) do
          Process.exit(pid, :kill)
        end
      end)
    end

    # A process that dies in the middle of a query ends the sandbox connection of the whole test
    # (the ownership proxy stops with its client). A test that kills a machine can end that way.
    # No connection is left to read, so the check is skipped.
    defp check_invariants do
      SuperPi.Testing.Invariants.assert_invariants!()
    rescue
      DBConnection.OwnershipError -> :skipped
    catch
      :exit, _reason -> :skipped
    end

    defp all_idle? do
      not Enum.any?(Locator.all(), fn {_id, pid} ->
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
      Wait.eventually(condition, timeout: timeout, interval: 20)
      :ok
    rescue
      ExUnit.AssertionError -> :ok
    end
  end

  defmodule SuperPi.Testing.Sandbox.WriterLock do
    @moduledoc false
    # A FIFO mutex for the tests that use the sandbox with `async: true`. The holder is a
    # token, not a process: the test process is gone when its `on_exit` rolls the transaction
    # back, and the lock must be held until then. The server is not linked to a test, so it
    # outlives them.

    use GenServer

    @spec acquire() :: reference()
    def acquire do
      pid =
        case GenServer.start(__MODULE__, nil, name: __MODULE__) do
          {:ok, pid} -> pid
          {:error, {:already_started, pid}} -> pid
        end

      GenServer.call(pid, :acquire, :infinity)
    end

    @spec release(reference() | nil) :: :ok
    def release(nil), do: :ok
    def release(token), do: GenServer.cast(__MODULE__, {:release, token})

    @impl true
    def init(nil), do: {:ok, %{holder: nil, queue: :queue.new()}}

    @impl true
    def handle_call(:acquire, from, %{holder: nil} = state) do
      token = make_ref()
      GenServer.reply(from, token)
      {:noreply, %{state | holder: token}}
    end

    def handle_call(:acquire, from, state),
      do: {:noreply, %{state | queue: :queue.in(from, state.queue)}}

    @impl true
    def handle_cast({:release, token}, %{holder: token} = state) do
      case :queue.out(state.queue) do
        {{:value, from}, queue} ->
          next = make_ref()
          GenServer.reply(from, next)
          {:noreply, %{state | holder: next, queue: queue}}

        {:empty, queue} ->
          {:noreply, %{state | holder: nil, queue: queue}}
      end
    end

    def handle_cast({:release, _stale}, state), do: {:noreply, state}
  end
end
