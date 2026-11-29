# Compiled only for tests, or when the host app sets `config :super_pi, :testing, true`.
if Mix.env() == :test or Application.compile_env(:super_pi, :testing, false) do
  defmodule SuperPi.Testing.Snapshot do
    @moduledoc """
    Exports the durable state of a database to a JSON-safe map and imports it again, for the
    compatibility snapshots in `test/fixtures/durable` (`SuperPi.Durable.CompatTest`).

    A snapshot holds every row of `conversations`, `entries`, `tasks`, `submissions`, `documents`
    and `document_revisions`, plus the value of the global sequence row (`record_ids`). Ids are
    kept as they are, so the references between rows stay valid. The map has:

      * `"schema_version"` - the version of this format (`schema_version/0`)
      * `"migration_version"` - the newest migration of the database that wrote the snapshot
      * `"tables"` - table name to a list of rows, each a map of column name to JSON value
      * `"global_seq"` - the value of the global sequence

    `import!/1` writes the rows with the columns that the snapshot has. A column that is absent
    keeps the default of the database, which is how a row written before a migration looks (for
    example a task without `lease` and `lease_expires_ms`). A column that the schema does not
    know raises.

    `import!/1` expects empty tables. Call `export/0` after `SuperPi.Durable.DeferredFlusher.flush_now!/0`,
    or documents that are still staged in memory are missing.
    """

    import Ecto.Query, only: [from: 2]

    alias SuperPi.Durable.Schemas.{
      Conversation,
      Document,
      DocumentRevision,
      Entry,
      Submission
    }

    alias SuperPi.Durable.Schemas.Task, as: TaskSchema
    alias SuperPi.Repo

    @schema_version 1

    # Order matters for the inserts: a row comes after the rows that it references.
    @tables [
      {"conversations", Conversation},
      {"entries", Entry},
      {"tasks", TaskSchema},
      {"submissions", Submission},
      {"documents", Document},
      {"document_revisions", DocumentRevision}
    ]

    # Columns that point into a table that is inserted later, or into the same table. They are
    # written after all rows exist, because PostgreSQL checks the references at once.
    @late_references %{
      "conversations" => [:parent_entry_id, :owner_task_id],
      "entries" => [:head_entry_id]
    }

    @typedoc "A snapshot as it is stored in a JSON file."
    @type t :: %{required(String.t()) => term()}

    @doc "The version of the snapshot format."
    @spec schema_version() :: pos_integer()
    def schema_version, do: @schema_version

    @doc "The newest migration version of the repository, for example `\"20261031000001\"`."
    @spec latest_migration_version() :: String.t()
    def latest_migration_version do
      :super_pi
      |> Application.app_dir("priv/repo/migrations")
      |> File.ls!()
      |> Enum.map(&(&1 |> String.split("_", parts: 2) |> hd()))
      |> Enum.max()
    end

    @doc "Exports every row of the durable tables. The result encodes with `Jason`."
    @spec export() :: t()
    def export do
      tables =
        Map.new(@tables, fn {name, schema} ->
          fields = schema.__schema__(:fields)

          rows =
            Repo.all(from(r in schema, order_by: r.id))
            |> Enum.map(fn row ->
              Map.new(fields, fn field -> {Atom.to_string(field), Map.fetch!(row, field)} end)
            end)

          {name, rows}
        end)

      %{
        "schema_version" => @schema_version,
        "migration_version" => latest_migration_version(),
        "tables" => tables,
        "global_seq" => global_seq()
      }
      |> Jason.encode!()
      |> Jason.decode!()
    end

    @doc """
    Writes a snapshot into the empty tables of the current database, raises the id counters of
    PostgreSQL past the imported ids and raises the global sequence to at least the snapshot's value.
    """
    @spec import!(t()) :: :ok
    def import!(%{"schema_version" => @schema_version, "tables" => tables} = snapshot) do
      Enum.each(@tables, fn {name, schema} ->
        rows = Map.get(tables, name, [])
        late = Map.get(@late_references, name, [])

        Enum.each(rows, fn row ->
          attrs = cast_row!(schema, row)
          Repo.insert_all(schema, [Map.drop(attrs, late)])
        end)
      end)

      Enum.each(@late_references, fn {name, columns} ->
        {_name, schema} = List.keyfind!(@tables, name, 0)

        Enum.each(Map.get(tables, name, []), fn row ->
          attrs = cast_row!(schema, row) |> Map.take(columns) |> Enum.reject(&is_nil(elem(&1, 1)))

          if attrs != [],
            do: Repo.update_all(from(r in schema, where: r.id == ^row["id"]), set: attrs)
        end)
      end)

      raise_counters!()
      raise_global_seq!(Map.get(snapshot, "global_seq", 0))
      :ok
    end

    def import!(%{"schema_version" => version}),
      do: raise(ArgumentError, "unsupported snapshot format version #{inspect(version)}")

    defp cast_row!(schema, row) do
      fields = schema.__schema__(:fields)

      Map.new(row, fn {column, value} ->
        field = String.to_existing_atom(column)

        field in fields or
          raise ArgumentError, "#{inspect(schema)} has no column #{inspect(column)}"

        {field, cast_value!(schema.__schema__(:type, field), value, column)}
      end)
    end

    defp cast_value!(_type, nil, _column), do: nil
    defp cast_value!(:map, value, _column), do: value

    defp cast_value!(type, value, column) do
      case Ecto.Type.cast(type, value) do
        {:ok, cast} -> cast
        :error -> raise ArgumentError, "cannot cast #{inspect(value)} for column #{column}"
      end
    end

    defp global_seq do
      Repo.one(from(r in "record_ids", where: r.name == "global_seq", select: r.seq)) || 0
    end

    defp raise_global_seq!(value) do
      Repo.update_all(from(r in "record_ids", where: r.name == "global_seq"),
        set: [seq: max(global_seq(), value)]
      )
    end

    # SQLite continues after the largest rowid. A PostgreSQL sequence does not know about ids that
    # were inserted by hand, and it never moves backwards here, so other tests keep their ids.
    defp raise_counters! do
      if Repo.active_repo() == SuperPi.Repo.Postgres do
        for {name, _schema} <- @tables do
          Repo.query!(
            "SELECT setval('#{name}_id_seq', GREATEST((SELECT COALESCE(MAX(id), 1) FROM #{name}), " <>
              "(SELECT last_value FROM #{name}_id_seq)))"
          )
        end
      end

      :ok
    end
  end
end
