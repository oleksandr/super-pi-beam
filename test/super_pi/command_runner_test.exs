defmodule SuperPi.CommandRunnerTest do
  use ExUnit.Case, async: false

  alias SuperPi.CommandRunner
  alias SuperPi.Testing.CommandRunner, as: Fake
  alias SuperPi.Testing.Wait

  describe "default implementation" do
    test "returns exit status and merged output" do
      assert {:ok, %{exit: 0, out: "hi\n"}} = CommandRunner.run(["sh", "-c", "echo hi"])
      assert {:ok, %{exit: 3, out: out}} = CommandRunner.run(["sh", "-c", "echo e >&2; exit 3"])
      assert out == "e\n"
    end

    test "honours :cd and :env" do
      dir = System.tmp_dir!() |> Path.join("cr_#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf(dir) end)

      assert {:ok, %{out: out}} =
               CommandRunner.run(["sh", "-c", "pwd; echo $CR_VAR"],
                 cd: dir,
                 env: [{"CR_VAR", "v1"}]
               )

      assert out =~ Path.basename(dir)
      assert out =~ "v1"
    end

    test "kills the command and returns :timeout" do
      assert {:error, :timeout} = CommandRunner.run(["sh", "-c", "sleep 30"], timeout: 100)
      # The timer message must not leak into the caller's mailbox.
      refute_received {:cmd_timeout, _}
    end

    test "kills the command when the calling process dies" do
      file = Path.join(System.tmp_dir!(), "cr_pid_#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm(file) end)

      caller =
        spawn(fn ->
          CommandRunner.run(["sh", "-c", "echo $$ > #{file}; exec sleep 30"])
        end)

      os_pid =
        Wait.eventually(fn ->
          case File.read(file) do
            {:ok, text} -> if String.ends_with?(text, "\n"), do: String.trim(text)
            _ -> nil
          end
        end)

      assert {_out, 0} = System.cmd("kill", ["-0", os_pid], stderr_to_stdout: true)

      Process.exit(caller, :kill)

      # The watcher process of the runner ends the command a moment after the caller is gone.
      Wait.eventually(fn ->
        match?(
          {_out, code} when code != 0,
          System.cmd("kill", ["-0", os_pid], stderr_to_stdout: true)
        )
      end)
    end

    test "a missing executable is an error, not a raise" do
      assert {:error, :enoent} = CommandRunner.run(["definitely-not-a-command-xyz"])
    end
  end

  describe "fake implementation" do
    setup do
      Fake.install!([{["git"], {:ok, %{exit: 1, out: "scripted"}}}])
      :ok
    end

    test "is selected by config and records calls" do
      assert CommandRunner.impl() == Fake
      assert {:ok, %{exit: 1, out: "scripted"}} = CommandRunner.run(["git", "x"], cd: "/w")
      assert {:ok, %{exit: 0, out: ""}} = CommandRunner.run(["other"])
      assert Fake.calls() == [{["git", "x"], [cd: "/w"]}, {["other"], []}]
    end
  end

  test "the default implementation is back after a test with the fake" do
    assert CommandRunner.impl() == SuperPi.CommandRunner.Default
  end
end
