defmodule SuperPi.Plugins.SkillsTest do
  use ExUnit.Case, async: true

  alias SuperPi.Plugins.Skills

  @moduletag :tmp_dir

  # A workspace with a `.git` marker, so discovery does not walk above it.
  defp workspace(tmp_dir) do
    ws = Path.join(tmp_dir, "ws")
    File.mkdir_p!(Path.join(ws, ".git"))
    ws
  end

  defp write_skill!(skills_dir, dir_name, front) do
    dir = Path.join(skills_dir, dir_name)
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "SKILL.md"), "---\n#{front}\n---\nBody of #{dir_name}.\n")
    Path.join(dir, "SKILL.md")
  end

  defp config(tmp_dir, ws, extra \\ %{}) do
    Map.merge(
      %{
        "workspacePaths" => [ws],
        "globalConfigDir" => Path.join(tmp_dir, "global"),
        "appDataDir" => Path.join(tmp_dir, "appdata")
      },
      extra
    )
  end

  defp index(cfg),
    do: cfg |> Map.fetch!("systemSections") |> Enum.find(&(&1["id"] == "skills_index"))

  test "identifies itself" do
    assert Skills.id() == "skills"
    assert Skills.name() =~ "Skills"
    assert Skills.description() =~ "skills"
  end

  test "is passive: it changes no state" do
    assert Skills.lifecycle_effects() == []
  end

  describe "before_agent_start/2" do
    test "leaves the config alone when no skill exists", %{tmp_dir: tmp} do
      cfg = config(tmp, workspace(tmp))
      assert {:ok, ^cfg} = Skills.before_agent_start(cfg, %{})
    end

    test "adds one index line per skill with its name, path and description", %{tmp_dir: tmp} do
      ws = workspace(tmp)

      a =
        write_skill!(Path.join(ws, ".agents/skills"), "alpha", "name: alpha\ndescription: Does A")

      b = write_skill!(Path.join(ws, ".agents/skills"), "beta", "name: beta\ndescription: Does B")

      {:ok, cfg} = Skills.before_agent_start(config(tmp, ws), %{})

      content = index(cfg)["content"]
      assert content =~ "Available skills (read SKILL.md before proceeding when relevant):"
      assert content =~ "- alpha (#{Path.expand(a)}): Does A"
      assert content =~ "- beta (#{Path.expand(b)}): Does B"
    end

    test "does not inline the body of a skill", %{tmp_dir: tmp} do
      ws = workspace(tmp)
      write_skill!(Path.join(ws, ".agents/skills"), "alpha", "name: alpha\ndescription: Does A")

      {:ok, cfg} = Skills.before_agent_start(config(tmp, ws), %{})
      refute index(cfg)["content"] =~ "Body of alpha"
    end

    test "keeps the existing sections and puts the index last", %{tmp_dir: tmp} do
      ws = workspace(tmp)
      write_skill!(Path.join(ws, ".agents/skills"), "alpha", "name: alpha\ndescription: d")
      sections = [%{"id" => "core", "content" => "Core."}, %{"id" => "extra", "content" => "X"}]

      {:ok, cfg} =
        Skills.before_agent_start(config(tmp, ws, %{"systemSections" => sections}), %{})

      assert Enum.map(cfg["systemSections"], & &1["id"]) == ["core", "extra", "skills_index"]
    end

    test "uses a default core section when there is none or the value is not a list", %{
      tmp_dir: tmp
    } do
      ws = workspace(tmp)
      write_skill!(Path.join(ws, ".agents/skills"), "alpha", "name: alpha\ndescription: d")

      for extra <- [%{}, %{"systemSections" => "oops"}, %{"systemSections" => nil}] do
        {:ok, cfg} = Skills.before_agent_start(config(tmp, ws, extra), %{})
        assert [%{"id" => "core"}, %{"id" => "skills_index"}] = cfg["systemSections"]
      end
    end

    test "replaces an index from an earlier call instead of stacking it", %{tmp_dir: tmp} do
      ws = workspace(tmp)
      write_skill!(Path.join(ws, ".agents/skills"), "alpha", "name: alpha\ndescription: d")

      {:ok, once} = Skills.before_agent_start(config(tmp, ws), %{})
      {:ok, twice} = Skills.before_agent_start(Map.merge(config(tmp, ws), once), %{})

      assert Enum.count(twice["systemSections"], &(&1["id"] == "skills_index")) == 1
    end

    test "drops the legacy index section", %{tmp_dir: tmp} do
      ws = workspace(tmp)
      write_skill!(Path.join(ws, ".agents/skills"), "alpha", "name: alpha\ndescription: d")
      sections = [%{"id" => "agy_skills_index", "content" => "old"}]

      {:ok, cfg} =
        Skills.before_agent_start(config(tmp, ws, %{"systemSections" => sections}), %{})

      assert Enum.map(cfg["systemSections"], & &1["id"]) == ["skills_index"]
    end

    test "finds global skills", %{tmp_dir: tmp} do
      ws = workspace(tmp)
      write_skill!(Path.join(tmp, "global/skills"), "gamma", "name: gamma\ndescription: Global")

      {:ok, cfg} = Skills.before_agent_start(config(tmp, ws), %{})
      assert index(cfg)["content"] =~ "- gamma ("
    end

    test "a workspace skill wins over a global skill of the same name", %{tmp_dir: tmp} do
      ws = workspace(tmp)

      write_skill!(
        Path.join(ws, ".agents/skills"),
        "same",
        "name: same\ndescription: from workspace"
      )

      write_skill!(
        Path.join(tmp, "global/skills"),
        "same",
        "name: same\ndescription: from global"
      )

      {:ok, cfg} = Skills.before_agent_start(config(tmp, ws), %{})
      content = index(cfg)["content"]

      assert content =~ "from workspace"
      refute content =~ "from global"
    end
  end
end
