defmodule SuperPi.Repo.SQLite do
  use Ecto.Repo,
    otp_app: :super_pi,
    adapter: Ecto.Adapters.SQLite3
end

defmodule SuperPi.Repo.Postgres do
  use Ecto.Repo,
    otp_app: :super_pi,
    adapter: Ecto.Adapters.Postgres
end

defmodule SuperPi.Repo do
  @moduledoc """
  Unified repository facade that dispatches to `SuperPi.Repo.SQLite` (default single-node WAL mode)
  or `SuperPi.Repo.Postgres` (a separate PostgreSQL instance; the only store a cluster of nodes can share) based on `:storage_backend` configuration.
  """

  @spec active_repo() :: module()
  def active_repo do
    case Application.get_env(:super_pi, :storage_backend, :sqlite) do
      :postgres ->
        SuperPi.Repo.Postgres

      :sqlite ->
        SuperPi.Repo.SQLite

      other ->
        raise ArgumentError,
              "unsupported :storage_backend #{inspect(other)} (expected :sqlite or :postgres)"
    end
  end

  def transaction(fun_or_multi, opts \\ []) do
    active_repo().transaction(fun_or_multi, opts)
  end

  def all(queryable, opts \\ []), do: active_repo().all(queryable, opts)
  def one(queryable, opts \\ []), do: active_repo().one(queryable, opts)
  def one!(queryable, opts \\ []), do: active_repo().one!(queryable, opts)
  def get(queryable, id, opts \\ []), do: active_repo().get(queryable, id, opts)
  def get!(queryable, id, opts \\ []), do: active_repo().get!(queryable, id, opts)
  def get_by(queryable, clauses, opts \\ []), do: active_repo().get_by(queryable, clauses, opts)
  def insert(struct_or_changeset, opts \\ []), do: active_repo().insert(struct_or_changeset, opts)

  def insert!(struct_or_changeset, opts \\ []),
    do: active_repo().insert!(struct_or_changeset, opts)

  def update(changeset, opts \\ []), do: active_repo().update(changeset, opts)
  def update!(changeset, opts \\ []), do: active_repo().update!(changeset, opts)
  def delete(struct_or_changeset, opts \\ []), do: active_repo().delete(struct_or_changeset, opts)

  def insert_all(schema_or_source, entries, opts \\ []),
    do: active_repo().insert_all(schema_or_source, entries, opts)

  def delete_all(queryable, opts \\ []), do: active_repo().delete_all(queryable, opts)

  def update_all(queryable, updates, opts \\ []),
    do: active_repo().update_all(queryable, updates, opts)

  def query!(sql, params \\ [], opts \\ []), do: active_repo().query!(sql, params, opts)

  @doc """
  The current time of the database server in Unix milliseconds. Task leases are compared on this
  time, so nodes with different clocks agree on when a lease ends.

  The expression differs per backend: PostgreSQL has `clock_timestamp()` (the time of the call,
  not of the transaction start), SQLite has `julianday('now')`, which works on every SQLite version.

  `SuperPi.Clock` differs from the real clock only in tests (the virtual clock). The difference
  is added, so a test that advances the virtual clock also advances database time. With the
  default clock the difference is zero.
  """
  @spec db_now_ms() :: integer()
  def db_now_ms do
    sql =
      case active_repo() do
        SuperPi.Repo.Postgres -> "SELECT (extract(epoch FROM clock_timestamp()) * 1000)::bigint"
        _ -> "SELECT CAST((julianday('now') - 2440587.5) * 86400000 AS INTEGER)"
      end

    %{rows: [[ms]]} = query!(sql)
    ms + (SuperPi.Clock.system_ms() - SuperPi.Clock.System.system_ms())
  end
end
