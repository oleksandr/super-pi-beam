defmodule SuperPi.DiscoveryTest do
  use SuperPi.DataCase, async: false

  alias SuperPi.Discovery

  defp tmp_dir!(label, suffix \\ "") do
    dir =
      Path.join(
        System.tmp_dir!(),
        "ws_more_#{label}_#{System.unique_integer([:positive])}#{suffix}"
      )

    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    dir
  end

  defp safe(fun) do
    {:ok, fun.()}
  rescue
    e -> {:raised, e}
  catch
    kind, reason -> {:caught, kind, reason}
  end

  defp workspace!(label) do
    ws = tmp_dir!(label)
    File.mkdir_p!(Path.join(ws, ".git"))
    File.mkdir_p!(Path.join(ws, ".agents"))
    ws
  end

  defp write_skill!(dir, name, frontmatter \\ nil) do
    File.mkdir_p!(Path.join(dir, name))
    fm = frontmatter || "name: #{name}\ndescription: d"
    File.write!(Path.join([dir, name, "SKILL.md"]), "---\n#{fm}\n---\nbody\n")
  end

  defp discover(ws, manifest) do
    File.write!(
      Path.join([ws, ".agents", "skills.json"]),
      if(is_binary(manifest), do: manifest, else: Jason.encode!(manifest))
    )

    g = tmp_dir!("glob")
    a = tmp_dir!("app")
    Discovery.discover_skills([ws], global_config_dir: g, app_data_dir: a)
  end

  describe "malformed skills.json must not crash discovery" do
    @malformed [
      {"string entries", ~s({"entries": ["skills/x"]})},
      {"null inherits", ~s({"inherits": null})},
      {"null entries", ~s({"entries": null})},
      {"map entries", ~s({"entries": {"path": "x"}})},
      {"non-binary include_only", ~s({"entries": [{"path": "s", "include_only": [1]}]})},
      {"non-binary exclude", ~s({"entries": [{"path": "s", "exclude": [null]}]})},
      {"string inherits", ~s({"inherits": ["other.json"]})}
    ]

    for {label, json} <- @malformed do
      test "#{label}" do
        ws = workspace!("mal")
        write_skill!(Path.join(ws, "s"), "one")

        result = safe(fn -> discover(ws, unquote(json)) end)

        assert {:ok, list} = result
        assert is_list(list)
      end
    end
  end

  describe "include_only / exclude patterns" do
    test "alternation is anchored as a whole: exclude [\"draft|wip\"]" do
      ws = workspace!("alt")
      src = Path.join(ws, "src")
      for n <- ["draft", "wip", "draft-x", "old-wip"], do: write_skill!(src, n)

      names =
        ws
        |> discover(%{"entries" => [%{"path" => "src", "exclude" => ["draft|wip"]}]})
        |> Enum.map(& &1.name)
        |> Enum.sort()

      assert names == ["draft-x", "old-wip"]
    end

    test "glob patterns from the moduledoc work: exclude [\"*-test\"]" do
      ws = workspace!("glob")
      src = Path.join(ws, "src")
      for n <- ["a-test", "b"], do: write_skill!(src, n)

      names =
        ws
        |> discover(%{"entries" => [%{"path" => "src", "exclude" => ["*-test"]}]})
        |> Enum.map(& &1.name)

      assert names == ["b"]
    end

    test "a glob include_only selects matching dirs: [\"a-*\"]" do
      ws = workspace!("globinc")
      src = Path.join(ws, "src")
      for n <- ["a-one", "b-two"], do: write_skill!(src, n)

      names =
        ws
        |> discover(%{"entries" => [%{"path" => "src", "include_only" => ["a-*"]}]})
        |> Enum.map(& &1.name)

      assert names == ["a-one"]
    end
  end

  describe "parse_skill_md frontmatter edge cases" do
    defp parse(frontmatter_file_content) do
      dir = tmp_dir!("skillmd")
      skill_dir = Path.join(dir, "dirname-skill")
      File.mkdir_p!(skill_dir)
      path = Path.join(skill_dir, "SKILL.md")
      File.write!(path, frontmatter_file_content)
      Discovery.parse_skill_md(path)
    end

    test "empty quoted name falls back to the directory name" do
      assert {:ok, %{name: "dirname-skill"}} = parse("---\nname: \"\"\ndescription: d\n---\nbody")
    end

    test "blank name falls back to the directory name" do
      assert {:ok, %{name: "dirname-skill"}} = parse("---\nname:\ndescription: d\n---\nbody")
    end

    test "single-quoted values are unquoted" do
      assert {:ok, %{name: "quoted"}} = parse("---\nname: 'quoted'\ndescription: d\n---\nbody")
    end

    test "an indented nested key does not shadow the top-level key" do
      assert {:ok, %{name: "top"}} =
               parse("---\nmetadata:\n  name: nested\nname: top\ndescription: d\n---\nbody")
    end

    test "plain multi-line continuation is kept" do
      assert {:ok, %{description: "first second"}} =
               parse("---\nname: n\ndescription: first\n  second\n---\nbody")
    end

    test "a leading BOM does not hide the frontmatter" do
      assert {:ok, %{name: "n"}} = parse("﻿---\nname: n\ndescription: d\n---\nbody")
    end

    test "empty-named skills do not collapse under uniq_by" do
      ws = workspace!("collapse")
      sk = Path.join([ws, ".agents", "skills"])
      write_skill!(sk, "one", "name: \"\"\ndescription: a")
      write_skill!(sk, "two", "name: \"\"\ndescription: b")

      names = ws |> discover(%{}) |> Enum.map(& &1.name) |> Enum.sort()
      assert names == ["one", "two"]
    end
  end

  describe "manifest path resolution" do
    test "an empty entry path is ignored, not resolved to the manifest dir" do
      ws = workspace!("emptypath")
      write_skill!(Path.join(ws, ".agents"), "stray")

      names = ws |> discover(%{"entries" => [%{"path" => ""}]}) |> Enum.map(& &1.name)
      refute "stray" in names
    end

    test "repo_root fallback uses the repo of the manifest, not the last ancestor" do
      ws1 = workspace!("repo1")
      ws2 = workspace!("repo2")
      write_skill!(Path.join(ws1, "shared"), "from-ws1")

      File.write!(
        Path.join([ws1, ".agents", "skills.json"]),
        Jason.encode!(%{"entries" => [%{"path" => "shared"}]})
      )

      names =
        [ws1, ws2]
        |> Discovery.discover_skills(
          global_config_dir: tmp_dir!("g"),
          app_data_dir: tmp_dir!("a")
        )
        |> Enum.map(& &1.name)

      assert "from-ws1" in names
    end
  end

  describe "rule dedupe by canonical path" do
    test "two paths to one rules file through a symlinked directory are deduped" do
      ws = workspace!("dirlink")
      File.write!(Path.join(ws, "AGENTS.md"), "rule")
      global = Path.join(tmp_dir!("parent"), "global_link")
      File.ln_s!(ws, global)

      rules = Discovery.discover_rule_files([ws], global_config_dir: global)
      assert length(rules) == 1, "got: #{inspect(rules)}"
    end

    test "two paths to one rules file through a symlink chain are deduped" do
      ws = workspace!("chain")
      store = tmp_dir!("store")
      real = Path.join(store, "rules.md")
      File.write!(real, "rule")
      hop = Path.join(store, "hop.md")
      File.ln_s!(real, hop)
      File.ln_s!(hop, Path.join(ws, "AGENTS.md"))
      File.ln_s!(real, Path.join(ws, "GEMINI.md"))

      rules = Discovery.discover_rule_files([ws], global_config_dir: tmp_dir!("g"))
      assert length(rules) == 1, "got: #{inspect(rules)}"
    end
  end

  describe "Discovery trusts directories outside the workspace" do
    test "with no .git, discovery does not walk up and load hooks.json from parent directories" do
      root = tmp_dir!("disc_root")
      ws = Path.join(root, "ws")
      File.mkdir_p!(ws)
      File.mkdir_p!(Path.join(root, ".agents"))
      planted = Path.join([root, ".agents", "hooks.json"])
      File.write!(planted, Jason.encode!(%{"x" => %{}}))

      files = Discovery.discover_hooks_files([ws], global_config_dir: tmp_dir!("disc_global"))

      refute Enum.any?(files, &String.ends_with?(&1, ".agents/hooks.json")),
             "loaded #{planted} from outside the workspace: #{inspect(files)}"
    end

    test "a rules file that is a symlink to a file outside the workspace is not injected" do
      root = tmp_dir!("disc_link")
      ws = Path.join(root, "ws")
      File.mkdir_p!(ws)
      secret = Path.join(root, "secret.txt")
      File.write!(secret, "TOP SECRET")
      File.ln_s!(secret, Path.join(ws, "AGENTS.md"))

      files = Discovery.discover_rule_files([ws], global_config_dir: tmp_dir!("disc_global2"))

      refute Enum.any?(files, fn f -> File.read(f) == {:ok, "TOP SECRET"} end),
             "symlinked file contents would be sent to the LLM provider"
    end
  end
end
