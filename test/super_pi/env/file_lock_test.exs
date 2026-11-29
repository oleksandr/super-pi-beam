defmodule SuperPi.Env.FileLockTest do
  use ExUnit.Case, async: false

  alias SuperPi.Env.FileLock

  setup do
    dir = Path.join(System.tmp_dir!(), "env_defects_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    %{dir: dir}
  end

  # Runs `fun` inside the lock server for `path`; returns the lock server pid.
  # Send `:release` to it to free the lock.
  defp hold_lock(path) do
    test = self()

    {:ok, _} =
      Task.start(fn ->
        FileLock.with_lock("defects", path, fn ->
          send(test, {:locked, self()})

          receive do
            :release -> :ok
          after
            10_000 -> :ok
          end
        end)
      end)

    assert_receive {:locked, lock_pid}, 2_000
    on_exit(fn -> send(lock_pid, :release) end)
    lock_pid
  end

  describe "FileLock" do
    test "with_lock timeout returns {:error, :lock_timeout} instead of exiting the caller", %{
      dir: dir
    } do
      path = Path.join(dir, "locked.txt")
      hold_lock(path)

      outcome =
        try do
          FileLock.with_lock("defects", path, 100, fn -> :ran end)
        catch
          :exit, reason -> {:exit, reason}
        end

      assert outcome == {:error, :lock_timeout}
    end

    test "a symlink alias of a locked path is blocked by the same lock", %{dir: dir} do
      path = Path.join(dir, "real.txt")
      alias_path = Path.join(dir, "alias.txt")
      File.write!(path, "x")
      :ok = File.ln_s(path, alias_path)

      hold_lock(path)
      test = self()

      {:ok, _} =
        Task.start(fn ->
          FileLock.with_lock("defects", alias_path, fn -> send(test, :alias_ran) end)
        end)

      refute_receive :alias_ran, 300, "symlink alias acquired a different lock than the real path"
    end
  end
end
