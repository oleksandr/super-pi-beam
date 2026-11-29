# Compiled only for tests, or when the host app sets `config :super_pi, :testing, true`.
if Mix.env() == :test or Application.compile_env(:super_pi, :testing, false) do
  defmodule SuperPi.Testing.FaultPoint do
    @moduledoc """
    Injects a fault at the nth write statement of a run, to sweep every write point of a turn.

    A telemetry handler on the Ecto query event of the active repo counts the write statements
    (`INSERT`, `UPDATE`, `DELETE` on a table of the schema) that processes other than the test
    process run. Reads, savepoints, sandbox bookkeeping and the fault's own statements are not
    counted, and neither is a statement that failed.

        fp = FaultPoint.start(at: 3, fault: :process)
        # ... drive the run, let the machine recover ...
        assert FaultPoint.fired(fp) >= 1
        FaultPoint.stop(fp)

    With no `:at` the handler only counts. A test runs once like that, reads `writes/1` as N, and
    runs again for each `at` from 1 to N.

    ## Faults

      * `:process` - kills the process that ran the nth write, right after the statement. A
        process that is inside a transaction is killed when its transaction has ended, because a
        process that dies inside the sandbox connection ends the connection of the whole test.
        Only a conversation machine counts as a write point of this fault: it is the process whose
        loss the recovery paths handle. `kill: :machine` is the default; `kill: :any` counts
        every process.
      * a database error - the nth write statement fails inside the database with a real driver
        error, so the production error paths see the structs that the drivers build:

          * `:serialization_failure` - `Postgrex.Error` with code `40001`
          * `:deadlock` - `Postgrex.Error` with code `40P01`
          * `:sqlite_error` - `Exqlite.Error` "attempt to write a readonly database"
            (`SQLITE_READONLY`). `SQLITE_BUSY` is not possible here: it needs a lock that another
            connection holds, and the sandbox connection holds the write lock of the whole test.

        The statement fails, so nothing of it is written, as with a lost transaction.

    ## Why the database raises

    A telemetry handler cannot raise into the caller. `:telemetry` catches the exception, detaches
    the handler and logs it, and `DBConnection` catches an exception of its `:log` callback too.
    The handler therefore arms the database after the write before the nth. On PostgreSQL a
    statement-level trigger on every table reads a sequence (`setval` and `last_value` are not
    transactional, so the fault fires once, whatever the transaction does) and raises with the
    chosen `SQLSTATE`. On SQLite `PRAGMA query_only` (a connection flag, also not transactional)
    makes the next write fail. The next write statement of any process takes the fault, so a
    run is deterministic only when its writes are ordered, which a turn is.

    The triggers and the sequence are created inside the sandbox transaction of the test, so they
    vanish with it. SQLite has no schema change.

    The module compiles only in `:test`, and where the host app sets `config :super_pi, :testing,
    true`.
    """

    alias SuperPi.Conversation.Locator

    @trigger_fn "sp_fault_check"
    @arm_seq "sp_fault_arm"
    @sqlstate %{serialization_failure: 2, deadlock: 3}

    @write_re ~r/^\s*(?:INSERT\s+INTO|UPDATE|DELETE\s+FROM)\s+(?:ONLY\s+)?"?([A-Za-z_][\w]*)"?/i

    defstruct [:id, :counters, :repo, :event, :config]

    @typedoc "A handle that `start/1` returns."
    @type t :: %__MODULE__{}

    @type fault :: :process | :serialization_failure | :deadlock | :sqlite_error

    @doc """
    Attaches the handler for the calling test process and returns its handle.

    Options:

      * `:at` - the 1-based index of the write that takes the fault. Omit it to count only.
      * `:fault` - see the moduledoc. Default `:process`. Needs `:at`.
      * `:kill` - `:machine` (default) or `:any`, the processes that count for `:process`.
    """
    @spec start(keyword()) :: t()
    def start(opts \\ []) do
      repo = SuperPi.Repo.active_repo()
      at = Keyword.get(opts, :at)
      fault = Keyword.get(opts, :fault, :process)
      db_fault? = at != nil and fault != :process

      tables = tables(repo)
      if db_fault?, do: install_trigger!(repo, fault, tables)

      # 1: write points counted, 2: faults fired, 3: the arm is set (a database fault).
      counters = :counters.new(3, [:atomics])
      id = {__MODULE__, make_ref()}
      event = repo.config()[:telemetry_prefix] ++ [:query]

      config = %{
        owner: self(),
        repo: repo,
        counters: counters,
        at: at,
        fault: fault,
        kill: Keyword.get(opts, :kill, :machine),
        tables: MapSet.new(tables)
      }

      :ok = :telemetry.attach(id, event, &__MODULE__.handle_event/4, config)
      handle = %__MODULE__{id: id, counters: counters, repo: repo, event: event, config: config}

      # The first write is the target: nothing precedes it that could arm the database.
      if db_fault? and at == 1, do: arm!(config)
      handle
    end

    @doc "Detaches the handler and clears the arm. Safe to call twice."
    @spec stop(t()) :: :ok
    def stop(%__MODULE__{id: id, config: config}) do
      :telemetry.detach(id)
      disarm!(config)
      :ok
    rescue
      # The sandbox connection ended with a killed process: nothing is left to clear.
      _ -> :ok
    catch
      :exit, _ -> :ok
    end

    @doc "How many write statements were counted."
    @spec writes(t()) :: non_neg_integer()
    def writes(%__MODULE__{counters: counters}), do: :counters.get(counters, 1)

    @doc "How many faults were injected. A sweep run asserts that this is at least 1."
    @spec fired(t()) :: non_neg_integer()
    def fired(%__MODULE__{counters: counters}), do: :counters.get(counters, 2)

    @doc "The database errors the active backend can raise."
    @spec db_faults() :: [fault()]
    def db_faults do
      case SuperPi.Repo.active_repo() do
        SuperPi.Repo.Postgres -> [:serialization_failure, :deadlock]
        _ -> [:sqlite_error]
      end
    end

    # --- Handler ---

    @doc false
    def handle_event(_event, _measurements, metadata, config) do
      if self() != config.owner and not internal?(metadata) do
        case metadata do
          %{result: {:error, error}} -> note_error(error, config)
          %{result: {:ok, _}} -> note_ok(metadata, config)
          _ -> :ok
        end
      end

      maybe_kill_after_transaction(config)
    end

    defp note_error(error, config) do
      if config.fault != :process and injected?(error, config.fault) do
        :counters.add(config.counters, 2, 1)
        # PostgreSQL disarms in the trigger, and the failed transaction would refuse a statement.
        if config.repo == SuperPi.Repo.SQLite, do: disarm!(config)
      end
    end

    defp note_ok(%{query: query}, config) when is_binary(query) do
      with table when is_binary(table) <- write_table(query),
           true <- MapSet.member?(config.tables, table),
           true <- counts?(config) do
        n = :counters.get(config.counters, 1) + 1
        :counters.put(config.counters, 1, n)
        act(n, config)
      end

      :ok
    end

    defp note_ok(_metadata, _config), do: :ok

    defp counts?(%{fault: :process, kill: :machine}), do: machine?(self())
    defp counts?(_config), do: true

    defp act(n, %{at: at, fault: :process} = config) when n == at do
      :counters.add(config.counters, 2, 1)

      if config.repo.in_transaction?() do
        Process.put({__MODULE__, :kill}, true)
      else
        Process.exit(self(), :kill)
      end
    end

    defp act(n, %{at: at} = config)
         when is_integer(at) and n == at - 1 and config.fault != :process,
         do: arm!(config)

    defp act(_n, _config), do: :ok

    # The commit of the transaction is a query event too, and the process is out of the
    # transaction when it returns.
    defp maybe_kill_after_transaction(config) do
      if Process.get({__MODULE__, :kill}, false) and not config.repo.in_transaction?() do
        Process.exit(self(), :kill)
      end
    end

    defp internal?(%{query: query}) when is_binary(query) do
      String.contains?(query, [@arm_seq, "query_only", @trigger_fn])
    end

    defp internal?(_), do: false

    defp injected?(%Postgrex.Error{postgres: %{code: code}}, :serialization_failure),
      do: code == :serialization_failure

    defp injected?(%Postgrex.Error{postgres: %{code: code}}, :deadlock),
      do: code == :deadlock_detected

    defp injected?(%Exqlite.Error{message: message}, :sqlite_error),
      do: message =~ "readonly"

    defp injected?(_error, _fault), do: false

    defp machine?(pid), do: Enum.any?(Locator.all(), fn {_id, machine} -> machine == pid end)

    @doc false
    @spec write_table(String.t()) :: String.t() | nil
    def write_table(query) do
      case Regex.run(@write_re, query) do
        [_, table] -> table
        _ -> nil
      end
    end

    # --- Arming ---

    defp arm!(%{repo: repo, fault: :sqlite_error}),
      do: Ecto.Adapters.SQL.query!(repo, "PRAGMA query_only = 1")

    defp arm!(%{repo: repo, fault: fault}),
      do: Ecto.Adapters.SQL.query!(repo, "SELECT setval('#{@arm_seq}', #{@sqlstate[fault]})")

    defp disarm!(%{repo: SuperPi.Repo.SQLite = repo, at: at, fault: fault})
         when at != nil and fault != :process,
         do: Ecto.Adapters.SQL.query!(repo, "PRAGMA query_only = 0")

    defp disarm!(%{repo: SuperPi.Repo.Postgres = repo, at: at, fault: fault})
         when at != nil and fault != :process,
         do: Ecto.Adapters.SQL.query!(repo, "SELECT setval('#{@arm_seq}', 1)")

    defp disarm!(_config), do: :ok

    defp tables(SuperPi.Repo.Postgres) do
      sql = "SELECT tablename FROM pg_tables WHERE schemaname = 'public'"
      names(SuperPi.Repo.Postgres, sql)
    end

    defp tables(repo) do
      sql = "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%'"
      names(repo, sql)
    end

    defp names(repo, sql) do
      %{rows: rows} = Ecto.Adapters.SQL.query!(repo, sql)
      rows |> List.flatten() |> Enum.reject(&(&1 == "schema_migrations"))
    end

    defp install_trigger!(SuperPi.Repo.SQLite, _fault, _tables), do: :ok

    defp install_trigger!(repo, _fault, tables) do
      q = &Ecto.Adapters.SQL.query!(repo, &1)

      q.("CREATE SEQUENCE #{@arm_seq} MINVALUE 1 MAXVALUE 10 START 1")

      q.("""
      CREATE FUNCTION #{@trigger_fn}() RETURNS trigger LANGUAGE plpgsql AS $$
      DECLARE v bigint;
      BEGIN
        SELECT last_value INTO v FROM #{@arm_seq};
        IF v > 1 THEN
          PERFORM setval('#{@arm_seq}', 1);
          IF v = 2 THEN
            RAISE EXCEPTION 'could not serialize access due to concurrent update'
              USING ERRCODE = '40001';
          ELSE
            RAISE EXCEPTION 'deadlock detected' USING ERRCODE = '40P01';
          END IF;
        END IF;
        RETURN NULL;
      END $$
      """)

      for table <- tables do
        q.("""
        CREATE TRIGGER sp_fault_#{table} BEFORE INSERT OR UPDATE OR DELETE ON "#{table}"
        FOR EACH STATEMENT EXECUTE FUNCTION #{@trigger_fn}()
        """)
      end

      :ok
    end
  end
end
