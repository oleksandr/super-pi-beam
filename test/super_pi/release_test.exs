defmodule SuperPi.ReleaseTest do
  # The tasks run Ecto.Migrator against the shared test repo.
  use SuperPi.DataCase, async: false

  alias SuperPi.Release

  test "migrate/0 succeeds when every migration has run" do
    assert :ok = Release.migrate()
  end

  test "migrate/0 is idempotent" do
    assert :ok = Release.migrate()
    assert :ok = Release.migrate()
  end

  test "rollback/1 takes a migration version as an integer" do
    # `apply/3` hides the call from the type checker, which would warn about the bad argument.
    for bad <- ["20261029000001", nil, 1.5] do
      assert_raise FunctionClauseError, fn -> apply(Release, :rollback, [bad]) end
    end
  end

  test "rollback/1 to a version above every applied one changes nothing" do
    # `to:` rolls back the versions at or above the argument. A version in the far future
    # matches none.
    assert :ok = Release.rollback(99_999_999_999_999)
    assert Release.migrate() == :ok
  end
end
