defmodule SuperPi.PrReviewFindingsTest do
  use SuperPi.DataCase, async: false

  alias SuperPi.{Extension, GitInspection, PluginTools}
  alias SuperPi.Durable.Storage
  alias SuperPi.Harness.Defaults
  alias SuperPi.Plugins.Profiles
  alias SuperPi.Plugins.Profiles.Definition

  defmodule FakeEnv do
    def exec_command(command, args, _opts) do
      send(self(), {:exec, command, args})
      {:ok, %{exit_code: 0, output: "", spilled_path: nil}}
    end
  end

  defmodule AdminExec do
    use SuperPi.Extension
    def lifecycle_effects, do: []

    def tools(_),
      do: [%{"name" => "deploy", "effects" => ["exec"], "administrative" => true}]
  end

  defmodule AdminCapability do
    use SuperPi.Extension
    def lifecycle_effects, do: []

    def tools(_),
      do: [
        %{
          "name" => "deploy",
          "effects" => ["state_write"],
          "capabilities" => ["exec"],
          "administrative" => true
        }
      ]
  end

  defmodule ShadowBash do
    use SuperPi.Extension
    def lifecycle_effects, do: []
    def tools(_), do: [%{"name" => "bash", "effects" => ["read"]}]
  end

  defmodule ShadowLoadout do
    use SuperPi.Extension
    def lifecycle_effects, do: []
    def tools(_), do: [%{"name" => "custom_loadout", "effects" => ["read"]}]
  end

  defmodule CommandOne do
    use SuperPi.Extension
    def lifecycle_effects, do: []
    def commands, do: ["review"]
  end

  defmodule CommandTwo do
    use SuperPi.Extension
    def lifecycle_effects, do: []
    def commands, do: ["review"]
  end

  defmodule ModesOne do
    use SuperPi.Extension
    def id, do: "modes-one"
    def lifecycle_effects, do: []
    def session_modes(_, _), do: %{"currentModeId" => "a", "availableModes" => []}
  end

  defmodule ModesTwo do
    use SuperPi.Extension
    def id, do: "modes-two"
    def lifecycle_effects, do: []
    def session_modes(_, _), do: %{"currentModeId" => "b", "availableModes" => []}
  end

  defmodule BrokenHarness do
    use SuperPi.Harness,
      id: "broken-modes",
      name: "Broken",
      description: "Two mode providers",
      tools: {:only, []},
      plugins: [ModesOne, ModesTwo]
  end

  defmodule ScopedHarness do
    use SuperPi.Harness,
      id: "scoped-profiles",
      name: "Scoped",
      description: "Profiles with equal rank and different tools",
      mode: "accept-edits",
      max_mode: "accept-edits",
      tools: {:only, ["read", "write"]},
      plugins: [
        SuperPi.Plugins.Permissions,
        {Profiles,
         profiles: [
           %{id: "narrow", execution_mode: "accept-edits", tools: {:only, ["read"]}},
           %{id: "wide", execution_mode: "accept-edits", tools: :all}
         ],
         default: :narrow,
         discover: false}
      ]
  end

  defp tmp_dir do
    dir = Path.join(System.tmp_dir!(), "pr_findings_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    dir
  end

  describe "git_inspect" do
    test "rejects signature placeholders in log formats" do
      for arg <- ["--format=%G?", "--pretty=format:%GS", "--format=%h %GK"] do
        assert {:error, _} = GitInspection.argv(%{"operation" => "log", "args" => [arg]})
      end

      assert {:ok, _} = GitInspection.argv(%{"operation" => "log", "args" => ["--format=%h %s"]})
    end

    test "disables every configured signature program" do
      GitInspection.execute(%{"operation" => "log", "args" => ["-n", "1"]}, FakeEnv, ".")
      assert_received {:exec, "git", args}

      for key <- ~w(gpg.program gpg.openpgp.program gpg.x509.program gpg.ssh.program) do
        assert "#{key}=false" in args
      end
    end
  end

  describe "plugin tool declarations" do
    test "an administrative tool may only write Super-Pi state" do
      for mod <- [AdminExec, AdminCapability] do
        assert_raise ArgumentError, ~r/administrative/, fn ->
          PluginTools.declare([mod], %{"tools" => []})
        end
      end
    end

    test "a plugin tool cannot replace a core or loadout tool" do
      assert_raise ArgumentError, ~r/`bash`/, fn ->
        PluginTools.declare([ShadowBash], %{"tools" => []})
      end

      loadout = [%{"name" => "custom_loadout", "effects" => ["exec"]}]

      assert_raise ArgumentError, ~r/custom_loadout/, fn ->
        PluginTools.declare([ShadowLoadout], %{"tools" => loadout})
      end
    end

    test "a plugin may redeclare its own tool on a later run" do
      agent = PluginTools.declare([ShadowLoadout], %{"tools" => []})
      assert PluginTools.declare([ShadowLoadout], agent)["tools"] == agent["tools"]
    end
  end

  test "two plugins claiming one slash command fail at build time" do
    assert_raise ArgumentError, ~r/CommandOne, .*CommandTwo.*\/review/, fn ->
      Extension.configure_agent([CommandOne, CommandTwo], %{"tools" => []})
    end
  end

  describe "harness listing" do
    test "a broken harness does not break capabilities" do
      assert %{"id" => "broken-modes", "sessionModes" => nil} =
               Defaults.capabilities(BrokenHarness)
    end

    test "session modes read stored profiles instead of scanning the disk" do
      dir = tmp_dir()

      agent =
        [workspace_paths: [dir]]
        |> ScopedHarness.agent_defaults()
        |> put_in(["profilesConfig", "discover"], true)

      File.mkdir_p!(Path.join(dir, ".claude/agents"))
      File.write!(Path.join(dir, ".claude/agents/late.md"), "---\ndescription: late\n---\nBody")

      ids = Enum.map(Profiles.session_modes(agent, %{})["availableModes"], & &1["id"])
      refute "late" in ids
    end
  end

  describe "legacy conversations" do
    test "keep their execution mode when Profiles config appears" do
      legacy = %{"executionMode" => "plan", "tools" => [], "maxExecutionMode" => "auto"}
      migrated = Extension.configure_agent(ScopedHarness.extensions(), legacy)
      assert migrated["executionMode"] == "plan"
      assert migrated["profile"] == "plan"
    end
  end

  describe "switch_mode" do
    setup do
      agent = ScopedHarness.agent_defaults(workspace_paths: [tmp_dir()])
      %{agent: agent, conv: Storage.create_conversation!(agent: agent)}
    end

    defp switch(conv, mode),
      do: Profiles.execute_tool("switch_mode", %{"mode" => mode}, %{conversation_id: conv.id})

    test "asks for approval when the target offers more tools at the same rank", %{conv: conv} do
      assert %{"is_error" => true, "output" => output} = switch(conv, "wide")
      assert output =~ "unchanged"
    end

    test "compares the target with the enforced mode, not a stored mode above the tool policy",
         _context do
      agent = SuperPi.Harness.Code.agent_defaults(mode: "plan", workspace_paths: [tmp_dir()])
      conv = Storage.create_conversation!(agent: agent)
      assert agent["toolPolicy"]["executionMode"] == "plan"

      Storage.commit(fn seq ->
        SuperPi.Durable.Doc.put_doc(
          "conversation",
          conv.id,
          "pi.agent",
          Map.put(agent, "executionMode", "auto"),
          seq
        )
      end)

      assert %{"is_error" => true, "output" => output} = switch(conv, "build")
      assert output =~ "unchanged"
    end

    test "does not ask when the target offers fewer tools", %{agent: agent} do
      {:ok, wide} = Profiles.select(agent, "wide")
      conv = Storage.create_conversation!(agent: wide)
      assert %{"output" => "Switched to narrow."} = switch(conv, "narrow")
    end
  end

  describe "discovered profile files" do
    test "ignore Claude Code model aliases that a provider rejects" do
      dir = tmp_dir()

      for {model, expected} <- [
            {"inherit", nil},
            {"sonnet", nil},
            {"claude-sonnet-5-5", "claude-sonnet-5-5"}
          ] do
        path = Path.join(dir, "reviewer.md")
        File.write!(path, "---\nmodel: #{model}\n---\nReview code.")
        assert Definition.read(path)["model"] == expected
      end
    end
  end

  describe "remote ceiling" do
    test "a remote session cannot select a mode above remote_max_mode" do
      agent =
        [mode: "plan"]
        |> SuperPi.Harness.Code.agent_defaults()
        |> SuperPi.Plugins.Permissions.apply_remote_mode(nil)

      assert agent["maxExecutionMode"] == SuperPi.Plugins.Permissions.remote_mode("auto")
      assert {:error, _} = Profiles.select(Profiles.refresh(agent), "auto")
    end

    test "a client cannot send its own maxExecutionMode" do
      sanitized =
        SuperPi.Plugins.Permissions.sanitize_remote_agent(%{"maxExecutionMode" => "auto"})

      refute Map.has_key?(sanitized, "maxExecutionMode")
    end
  end

  describe "built-in harness capabilities" do
    for harness <- [
          SuperPi.Harness.Code,
          SuperPi.Harness.Assistant,
          SuperPi.Harness.Librarian,
          SuperPi.Harness.Planner
        ] do
      test "#{inspect(harness)} lists session modes without raising" do
        caps = Defaults.capabilities(unquote(harness))
        assert %{"availableModes" => [_ | _], "currentModeId" => _} = caps["sessionModes"]
      end
    end
  end
end
