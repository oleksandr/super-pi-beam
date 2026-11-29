defmodule SuperPi.Env.SandboxRunnerTest do
  use ExUnit.Case, async: false

  alias SuperPi.Env.SandboxRunner

  setup do
    dir = Path.join(System.tmp_dir!(), "env_defects_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    %{dir: dir}
  end

  describe "SandboxRunner spill file" do
    defp run_spill(dir, content, threshold \\ 10_000) do
      src = Path.join(dir, "big.txt")
      File.write!(src, content)

      {:ok, res} = SandboxRunner.exec_command("cat", [src], spill_threshold_bytes: threshold)
      assert is_binary(res.spilled_path), "expected output to spill"
      on_exit(fn -> File.rm(res.spilled_path) end)
      res
    end

    test "non-ASCII output round-trips byte-exact through the spill file", %{dir: dir} do
      content = String.duplicate("é", 20_000)
      res = run_spill(dir, content)

      md5 = fn bin -> Base.encode16(:crypto.hash(:md5, bin)) end

      assert md5.(File.read!(res.spilled_path)) == md5.(content),
             "spill file content differs from command output"
    end

    test "spill file is created with mode 0600", %{dir: dir} do
      res = run_spill(dir, String.duplicate("a", 20_000))

      %{mode: mode} = File.stat!(res.spilled_path)
      assert Bitwise.band(mode, 0o777) == 0o600
    end

    test "preview is valid UTF-8 even when the cut lands inside a codepoint", %{dir: dir} do
      # "a" shifts every 2-byte codepoint to an odd offset, so byte 16_384 splits one.
      res = run_spill(dir, "a" <> String.duplicate("é", 150_000), 200_000)

      assert String.valid?(res.output), "preview was cut in the middle of a UTF-8 codepoint"
    end
  end

  describe "SandboxRunner process handling" do
    test "a timed-out command and its grandchildren are killed" do
      n = 700_000 + :rand.uniform(99_999)
      marker = "sleep #{n}"
      on_exit(fn -> System.cmd("pkill", ["-f", marker]) end)

      result = SandboxRunner.exec_command("sh", ["-c", "#{marker} & wait"], timeout_ms: 300)
      assert {:error, %{type: "tool_timeout"}} = result

      survivors =
        try do
          SuperPi.Testing.Wait.eventually(
            fn -> match?({_, 1}, System.cmd("pgrep", ["-f", marker])) end,
            interval: 100,
            timeout: 1_000
          )

          :gone
        rescue
          ExUnit.AssertionError -> :alive
        end

      assert survivors == :gone, "OS process `#{marker}` survived the timeout"
    end

    test "partial output is kept when the command exits non-zero" do
      {:ok, res} = SandboxRunner.exec_command("sh", ["-c", "echo partial-output; exit 3"])

      assert res.exit_code == 3
      assert res.output =~ "partial-output"
    end
  end
end
