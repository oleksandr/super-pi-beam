defmodule SuperPi.Repo.Migrations.AddTaskLease do
  use Ecto.Migration

  # The lease of a running task. `lease` is a random token that fences the old owner after a
  # takeover. `lease_expires_ms` is the end of the lease in Unix milliseconds of database time
  # (an integer, so SQLite and PostgreSQL compare it the same way). Both are null for a task that
  # no machine holds, and for rows written before this migration.
  def change do
    alter table(:tasks) do
      add :lease, :string
      add :lease_expires_ms, :bigint
    end
  end
end
