defmodule SuperPi.Testing.Contracts.StorageContractSQLiteTest do
  @moduledoc "The storage contract on SQLite, the default backend."
  use SuperPi.Testing.Contracts.Storage, backend: :sqlite
end

defmodule SuperPi.Testing.Contracts.StorageContractPostgresTest do
  @moduledoc """
  The storage contract on PostgreSQL. Tagged `:postgres`: `make test-postgres` runs it.
  """
  use SuperPi.Testing.Contracts.Storage, backend: :postgres
end
