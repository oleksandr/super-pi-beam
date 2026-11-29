defmodule SuperPi.Env.SharedTest do
  @moduledoc """
  The shared-storage environment. On SQLite no advisory lock is taken and every operation is the one
  of `SuperPi.Env.Local`; on PostgreSQL each write takes a transaction-scoped advisory lock, so the
  test needs the database sandbox. The PostgreSQL lock is in `durable/postgres_concurrency_test.exs`.
  """
  use SuperPi.DataCase, async: false

  alias SuperPi.Env.Shared

  setup do
    dir = Path.join(System.tmp_dir!(), "env_shared_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    %{dir: dir}
  end

  test "names itself shared" do
    assert Shared.id() == "shared"
  end

  describe "lock_key/1" do
    test "is a signed 64-bit integer" do
      key = Shared.lock_key("/some/path")
      assert is_integer(key)
      assert key >= -9_223_372_036_854_775_808 and key <= 9_223_372_036_854_775_807
    end

    test "is stable for a path and differs between paths" do
      assert Shared.lock_key("/a/b") == Shared.lock_key("/a/b")
      assert Shared.lock_key("/a/b") != Shared.lock_key("/a/c")
    end

    test "is the same for two spellings of one path" do
      assert Shared.lock_key("/a/b/../b/file") == Shared.lock_key("/a/b/file")
    end
  end

  describe "files" do
    test "write_file then read_file", %{dir: dir} do
      path = Path.join(dir, "f.txt")
      assert :ok = Shared.write_file(path, "hello")
      assert {:ok, "hello"} = Shared.read_file(path)
    end

    test "write_file replaces the content", %{dir: dir} do
      path = Path.join(dir, "f.txt")
      :ok = Shared.write_file(path, "one")
      :ok = Shared.write_file(path, "two")
      assert File.read!(path) == "two"
    end

    test "edit_file replaces text and counts the replacements", %{dir: dir} do
      path = Path.join(dir, "f.txt")
      File.write!(path, "alpha beta")

      assert {:ok, %{replacements: 1}} = Shared.edit_file(path, "beta", "gamma")
      assert File.read!(path) == "alpha gamma"
    end

    test "edit_file with text that is not in the file is an error and changes nothing", %{
      dir: dir
    } do
      path = Path.join(dir, "f.txt")
      File.write!(path, "alpha")

      assert {:error, _} = Shared.edit_file(path, "zzz", "x")
      assert File.read!(path) == "alpha"
    end

    test "read_file of a missing file is an error", %{dir: dir} do
      assert {:error, _} = Shared.read_file(Path.join(dir, "missing"))
    end

    test "list_files lists what was written", %{dir: dir} do
      Shared.write_file(Path.join(dir, "a.txt"), "x")
      Shared.write_file(Path.join(dir, "b.txt"), "y")

      assert {:ok, files} = Shared.list_files(dir)
      assert Enum.sort(files) == ["a.txt", "b.txt"]
    end

    test "scan_lines finds a pattern", %{dir: dir} do
      Shared.write_file(Path.join(dir, "a.txt"), "one\nneedle here\nthree\n")

      assert {:ok, [match]} = Shared.scan_lines(dir, "needle")
      assert inspect(match) =~ "needle here"
    end

    test "exec_command runs a command", %{dir: dir} do
      assert {:ok, %{exit_code: 0, output: output}} =
               Shared.exec_command("echo", ["hello"], cwd: dir)

      assert output =~ "hello"
    end

    test "writers of one path in parallel leave one complete value", %{dir: dir} do
      path = Path.join(dir, "race.txt")

      1..20
      |> Task.async_stream(fn i -> Shared.write_file(path, String.duplicate("#{i}", 50)) end,
        max_concurrency: 10
      )
      |> Stream.run()

      whole_values = for i <- 1..20, do: String.duplicate("#{i}", 50)
      assert File.read!(path) in whole_values
    end
  end
end
