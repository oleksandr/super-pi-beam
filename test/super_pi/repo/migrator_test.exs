defmodule SuperPi.Repo.MigratorTest do
  # Reads the migration table of the shared test database and sets an application flag.
  use SuperPi.DataCase, async: false

  alias SuperPi.Repo.Migrator

  setup do
    previous = Application.fetch_env(:super_pi, :auto_migrate)

    on_exit(fn ->
      case previous do
        {:ok, v} -> Application.put_env(:super_pi, :auto_migrate, v)
        :error -> Application.delete_env(:super_pi, :auto_migrate)
      end
    end)
  end

  test "child_spec/1 is temporary, so a finished run is never restarted" do
    assert %{id: Migrator, restart: :temporary, start: {Migrator, :start_link, [[]]}} =
             Migrator.child_spec([])
  end

  test "migrate!/0 applies nothing when the test database is up to date" do
    assert Migrator.migrate!() == []
  end

  test "start_link/1 runs the migrations and returns :ignore, so it never stays supervised" do
    Application.put_env(:super_pi, :auto_migrate, true)
    assert :ignore = Migrator.start_link([])
  end

  test "start_link/1 skips the migrations when auto_migrate is false" do
    Application.put_env(:super_pi, :auto_migrate, false)

    # A call to migrate!/0 would reach the repo. Without the sandbox connection it would fail,
    # so this proves that the flag keeps the migrator away from the repo.
    Ecto.Adapters.SQL.Sandbox.checkin(SuperPi.Repo.active_repo())
    assert :ignore = Migrator.start_link([])
  end
end
