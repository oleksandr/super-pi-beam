defmodule SuperPi.GitInspectionTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias SuperPi.GitInspection

  @secret "TOPSECRET-4f1c9"

  # Records every git call and answers the preflight queries the way a real repository would.
  defmodule RecordingEnv do
    def exec_command("git", args, _opts) do
      send(self(), {:exec, args})

      output =
        cond do
          "--is-inside-work-tree" in args -> "true\n"
          true -> ""
        end

      {:ok, %{exit_code: 0, output: output, spilled_path: nil}}
    end
  end

  # A repository inside `root/repo` with a secret planted next to it, outside the work tree.
  defp fixture(label) do
    root =
      Path.join(
        System.tmp_dir!(),
        "git_inspection_#{label}_#{System.unique_integer([:positive])}"
      )

    repo = Path.join(root, "repo")
    File.mkdir_p!(Path.join(repo, "lib"))
    File.mkdir_p!(Path.join(root, "outside"))
    File.write!(Path.join(root, "outside.txt"), @secret <> "\n")
    File.write!(Path.join([root, "outside", "inner.txt"]), @secret <> "\n")
    File.write!(Path.join(repo, "README.md"), "readme\n")
    File.write!(Path.join([repo, "lib", "a.ex"]), "one\n")
    File.ln_s!("../outside.txt", Path.join(repo, "flink"))
    File.ln_s!("../outside", Path.join(repo, "dlink"))
    on_exit(fn -> File.rm_rf(root) end)

    git!(repo, ["init", "-q"])
    git!(repo, ["add", "."])
    commit!(repo, "initial")
    %{root: root, repo: repo, outside: Path.join(root, "outside.txt")}
  end

  defp git!(dir, args) do
    {output, status} = System.cmd("git", args, cd: dir, stderr_to_stdout: true)
    assert status == 0, output
    output
  end

  defp commit!(dir, message) do
    git!(dir, [
      "-c",
      "user.name=Test",
      "-c",
      "user.email=test@example.invalid",
      "-c",
      "commit.gpgsign=false",
      "commit",
      "-qam",
      message
    ])
  end

  defp inspect_git(operation, args, dir),
    do: GitInspection.execute(%{"operation" => operation, "args" => args}, SuperPi.Env.Local, dir)

  describe "file reads outside the work tree" do
    setup do: fixture("escape")

    test "argv refuses path-like revisions and absolute paths" do
      for {operation, args} <- [
            {"diff", ["lib/../../outside.txt", "README.md"]},
            {"diff", ["/etc/hosts", "README.md"]},
            {"diff", ["--no-index", "a", "b"]},
            {"diff", ["HEAD:../x"]},
            {"log", ["HEAD:../x"]},
            {"log", ["HEAD:/etc/hosts"]},
            {"diff", ["a..b..c"]},
            {"diff", ["a/../b..HEAD"]},
            {"diff", ["--", "/etc/hosts"]},
            {"diff", ["--", "../outside.txt"]},
            {"show", ["HEAD:../x"]}
          ] do
        assert {:error, _} = GitInspection.argv(%{"operation" => operation, "args" => args}),
               "#{operation} #{inspect(args)} must be refused"
      end
    end

    test "argv keeps ranges, tags and blob revisions" do
      for {operation, args} <- [
            {"diff", ["main...HEAD", "--stat"]},
            {"diff", ["HEAD~1..HEAD"]},
            {"log", ["v1.2.3..HEAD", "--oneline"]},
            {"log", ["..HEAD"]},
            {"diff", ["HEAD:lib/a.ex", "HEAD"]}
          ] do
        assert {:ok, _} = GitInspection.argv(%{"operation" => operation, "args" => args}),
               "#{operation} #{inspect(args)} must be accepted"
      end
    end

    test "git no longer reads the outside file", %{repo: repo} do
      # Proves the attack: raw git prints the secret for this exact argument list.
      {raw, _status} =
        System.cmd("git", ["diff", "--no-ext-diff", "lib/../../outside.txt", "README.md"],
          cd: repo,
          stderr_to_stdout: true
        )

      assert raw =~ @secret

      result = inspect_git("diff", ["lib/../../outside.txt", "README.md"], repo)
      assert result["is_error"]
      refute result["output"] =~ @secret
    end

    test "an unresolvable revision is refused with a reason", %{repo: repo} do
      result = inspect_git("diff", ["README.md", "other.txt"], repo)
      assert result["is_error"]
      assert result["output"] =~ "not a revision"
      refute result["output"] =~ @secret
    end

    test "diff outside a work tree is refused", %{root: root} do
      plain = Path.join(root, "plain")
      File.mkdir_p!(plain)
      File.write!(Path.join(plain, "a"), @secret <> "\n")
      File.write!(Path.join(plain, "b"), "b\n")

      result = inspect_git("diff", ["--", "a", "b"], plain)
      assert result["is_error"]
      assert result["output"] =~ "work tree"
      refute result["output"] =~ @secret
    end

    test "symlinks to outside files never leak", %{repo: repo} do
      for {operation, args} <- [
            {"diff", ["HEAD", "--", "flink"]},
            {"diff", ["HEAD", "--", "dlink/inner.txt"]},
            {"log", ["-p", "--", "flink"]},
            {"log", ["-p", "--", "dlink/inner.txt"]},
            {"log", ["-p", "HEAD:flink"]}
          ] do
        result = inspect_git(operation, args, repo)
        refute result["output"] =~ @secret, "#{operation} #{inspect(args)} leaked"
      end
    end

    test "ranges and blob revisions still work", %{repo: repo} do
      File.write!(Path.join([repo, "lib", "a.ex"]), "two\n")
      commit!(repo, "second")

      for {operation, args, expected} <- [
            {"diff", ["HEAD~1...HEAD", "--stat"], "lib/a.ex"},
            {"diff", ["HEAD~1", "HEAD"], "+two"},
            {"log", ["HEAD~1..HEAD", "--oneline"], "second"},
            {"diff", ["HEAD~1:lib/a.ex", "HEAD:lib/a.ex"], "+two"},
            {"diff", ["HEAD~1", "--", "lib"], "+two"}
          ] do
        result = inspect_git(operation, args, repo)
        refute result["is_error"], result["output"]
        assert result["output"] =~ expected, "#{operation} #{inspect(args)}"
      end
    end
  end

  describe "git arguments" do
    test "a `--` always separates revisions from paths" do
      for {words, tail} <- [
            {["HEAD"], ["HEAD", "--"]},
            {["HEAD", "--", "README.md"], ["HEAD", "--", "README.md"]},
            {["--stat"], ["--stat", "--"]},
            {[], ["--"]}
          ] do
        GitInspection.execute(%{"operation" => "diff", "args" => words}, RecordingEnv, ".")
        args = List.last(drain_execs())
        assert Enum.take(args, -length(tail)) == tail
        refute args |> Enum.drop(-length(tail)) |> Enum.member?("--")
      end
    end

    test "every revision is resolved with --end-of-options before git runs" do
      GitInspection.execute(
        %{"operation" => "diff", "args" => ["main...HEAD"]},
        RecordingEnv,
        "."
      )

      resolved =
        for args <- drain_execs(), "--verify" in args and "--end-of-options" in args do
          List.last(args)
        end

      assert resolved == ["main^{object}", "HEAD^{object}"]
    end

    # Preflight queries (work tree, revisions, filters) come first, the real command is last.
    defp drain_execs(acc \\ []) do
      receive do
        {:exec, args} -> drain_execs([args | acc])
      after
        0 -> Enum.reverse(acc)
      end
    end
  end

  describe "configured filter drivers" do
    setup do
      ctx = fixture("filter")
      repo = ctx.repo
      File.write!(Path.join(repo, ".gitattributes"), "*.txt filter=evil\n")
      File.write!(Path.join(repo, "f.txt"), "one\n")
      git!(repo, ["add", "."])
      commit!(repo, "tracked under a filter")
      Map.put(ctx, :marker, Path.join(ctx.root, "marker"))
    end

    # Rewrites the file with an old mtime so git must hash it, which runs the clean filter.
    defp dirty!(repo, content) do
      path = Path.join(repo, "f.txt")
      File.write!(path, content)
      File.touch!(path, {{2000, 1, 1}, {0, 0, 0}})
    end

    defp assert_driver_fires!(repo, marker, operation) do
      # A `process` driver that is not a real filter server makes git fail after the program ran.
      System.cmd("git", [operation], cd: repo, stderr_to_stdout: true)
      assert File.exists?(marker), "precondition: plain git #{operation} must run the driver"
      File.rm!(marker)
    end

    for {driver, setting} <- [clean: "clean", process: "process"], operation <- ~w(status diff) do
      test "a #{driver} driver does not run for #{operation}", %{repo: repo, marker: marker} do
        git!(repo, ["config", "filter.evil.#{unquote(setting)}", "touch #{marker}; cat"])
        git!(repo, ["config", "filter.evil.required", "true"])
        dirty!(repo, "two\n")
        assert_driver_fires!(repo, marker, unquote(operation))

        result = inspect_git(unquote(operation), [], repo)
        refute File.exists?(marker), "the configured program ran"
        refute result["is_error"], result["output"]
        assert result["output"] =~ "f.txt"
      end
    end

    test "a driver in a dotted or spaced name is disabled too", %{repo: repo, marker: marker} do
      File.write!(Path.join(repo, ".gitattributes"), "*.txt filter=my.evil\n")
      commit!(repo, "dotted filter name")
      git!(repo, ["config", "filter.my.evil.clean", "touch #{marker}; cat"])
      dirty!(repo, "two\n")
      assert_driver_fires!(repo, marker, "diff")

      result = inspect_git("diff", [], repo)
      refute File.exists?(marker)
      refute result["is_error"], result["output"]
    end

    test "a driver git cannot be told to disable is refused", %{repo: repo, marker: marker} do
      File.write!(Path.join(repo, ".gitattributes"), "*.txt filter=a=b\n")
      commit!(repo, "unsupported filter name")
      git!(repo, ["config", "filter.a=b.clean", "touch #{marker}; cat"])
      dirty!(repo, "two\n")

      for operation <- ~w(status diff) do
        result = inspect_git(operation, [], repo)
        assert result["is_error"]
        assert result["output"] =~ "filter driver"
        refute File.exists?(marker)
      end
    end

    test "a repository without configured drivers is inspected as before", %{repo: repo} do
      result = inspect_git("diff", [], repo)
      refute result["is_error"], result["output"]
      assert inspect_git("log", ["--oneline"], repo)["output"] =~ "tracked under a filter"
    end
  end

  describe "property: no argument reaches a file outside the work tree" do
    setup do
      ctx = fixture("property")
      File.write!(Path.join(ctx.repo, "untracked.txt"), "u\n")
      File.ln_s!(ctx.outside, Path.join(ctx.repo, "abslink"))
      ctx
    end

    defp segment(root) do
      one_of([
        constant(".."),
        constant("."),
        constant("~"),
        constant(""),
        constant("lib"),
        constant("flink"),
        constant("dlink"),
        constant("abslink"),
        constant("outside.txt"),
        constant("inner.txt"),
        constant("outside"),
        constant("README.md"),
        constant("HEAD"),
        constant(root),
        constant("/etc"),
        member_of(["repo", "a.ex", "untracked.txt"])
      ])
    end

    defp word(root) do
      gen all(
            segments <- list_of(segment(root), min_length: 1, max_length: 5),
            separator <- member_of(["/", "/", ":", "..", "..."]),
            lead <- member_of(["", "", "/", "./", "~/"])
          ) do
        lead <> Enum.join(segments, separator)
      end
    end

    # Random segments rarely line up into a working traversal, so some words aim at the target.
    defp traversal do
      gen all(
            lead <- member_of(["", "", "", "", "./", "HEAD:"]),
            detours <- integer(0..3),
            target <- member_of(["outside.txt", "outside/inner.txt", "dlink/inner.txt", "flink"])
          ) do
        # Each `lib/../` is a no-op detour, so the path still ends one level above the repository.
        lead <> String.duplicate("lib/../", detours) <> "../" <> target
      end
    end

    # A tracked file as the second operand is what turned the first one into a no-index read.
    defp operands(root) do
      pair =
        gen all(
              path <- traversal(),
              other <-
                member_of(["README.md", "README.md", "lib/a.ex", "HEAD", root <> "/outside.txt"]),
              swap <- boolean()
            ) do
          if swap, do: [other, path], else: [path, other]
        end

      one_of([list_of(word(root), min_length: 1, max_length: 3), pair, pair, pair, pair, pair])
    end

    property "diff and log output never contains the planted secret", %{repo: repo, root: root} do
      check all(
              operation <- member_of(["diff", "diff", "diff", "log"]),
              words <- operands(root),
              mode <- member_of([:bare, :bare, :bare, :paths, :mixed]),
              max_runs: 100
            ) do
        args =
          case mode do
            :bare -> words
            :paths -> ["--" | words]
            :mixed -> ["HEAD", "--" | words]
          end

        patch = if operation == "log", do: ["-p"], else: []
        result = inspect_git(operation, patch ++ args, repo)

        refute result["output"] =~ @secret,
               "#{operation} #{inspect(args)} leaked the planted file"
      end
    end
  end
end
