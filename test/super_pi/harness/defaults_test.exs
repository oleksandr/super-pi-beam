defmodule SuperPi.Harness.DefaultsTest do
  use ExUnit.Case, async: false

  alias SuperPi.Harness.Defaults

  defmodule Plain do
    use SuperPi.Harness, id: "defaults-plain", name: "Plain", description: "Nothing declared"
  end

  defmodule Declared do
    use SuperPi.Harness,
      id: "defaults-declared",
      name: "Declared",
      description: "Declares every setting",
      model: "declared-model",
      effort: "high",
      mode: "plan",
      max_mode: "accept-edits",
      workspace: %{"kind" => "none", "network" => false},
      tools: {:only, ["read", "grep"]},
      prompt: "You are declared.",
      plugins: [SuperPi.Plugins.Todo]
  end

  defmodule Knowledge do
    use SuperPi.Harness,
      id: "defaults-knowledge",
      name: "Knowledge",
      description: "Reads a vault",
      workspace: :knowledge_paths,
      tools: {:except, ["bash", "write", "edit"]}
  end

  defmodule Tagging do
    use SuperPi.Extension

    def id, do: "tagging"

    @impl true
    def configure_agent(agent, ctx), do: Map.put(agent, "seenOptions", ctx.initial_options)
  end

  defmodule Tagged do
    use SuperPi.Harness,
      id: "defaults-tagged",
      name: "Tagged",
      description: "Has a plugin that configures the agent",
      plugins: [Tagging]
  end

  @env_keys [
    :default_model,
    :workspace_paths,
    :knowledge_paths,
    :planning_model,
    :implementation_model
  ]

  setup do
    saved = Enum.map(@env_keys, &{&1, Application.fetch_env(:super_pi, &1)})

    on_exit(fn ->
      Enum.each(saved, fn
        {key, {:ok, value}} -> Application.put_env(:super_pi, key, value)
        {key, :error} -> Application.delete_env(:super_pi, key)
      end)
    end)

    Enum.each(@env_keys, &Application.delete_env(:super_pi, &1))
  end

  defp tool_names(agent), do: Enum.map(agent["tools"], & &1["name"])

  describe "model" do
    test "resolves in the order opts, declaration, application environment, fallback" do
      assert Defaults.default_model() == "gemini-3-flash-preview"
      assert Plain.agent_defaults()["model"] == "gemini-3-flash-preview"

      Application.put_env(:super_pi, :default_model, "env-model")
      assert Defaults.default_model() == "env-model"
      assert Plain.agent_defaults()["model"] == "env-model"
      assert Declared.agent_defaults()["model"] == "declared-model"
      assert Declared.agent_defaults(model: "opts-model")["model"] == "opts-model"
    end
  end

  describe "effort and modes" do
    test "fall back to medium and accept-edits" do
      agent = Plain.agent_defaults()

      assert agent["effort"] == "medium"
      assert agent["executionMode"] == "accept-edits"
      assert agent["maxExecutionMode"] == "accept-edits"
    end

    test "come from the declaration, and opts win for effort and mode but not for the ceiling" do
      agent = Declared.agent_defaults()

      assert {agent["effort"], agent["executionMode"], agent["maxExecutionMode"]} ==
               {"high", "plan", "accept-edits"}

      agent = Declared.agent_defaults(effort: "low", mode: "auto")

      assert {agent["effort"], agent["executionMode"], agent["maxExecutionMode"]} ==
               {"low", "auto", "accept-edits"}
    end

    test "the ceiling is the declared mode when :max_mode is absent" do
      defmodule Planning do
        use SuperPi.Harness, id: "defaults-planning", name: "P", description: "d", mode: "plan"
      end

      assert Planning.agent_defaults()["maxExecutionMode"] == "plan"
    end
  end

  describe "workspace" do
    test "paths come from opts, then the application environment, then the working directory" do
      assert Plain.agent_defaults()["workspacePaths"] == [File.cwd!()]

      Application.put_env(:super_pi, :workspace_paths, ["/tmp/ws-env"])
      assert Plain.agent_defaults()["workspacePaths"] == ["/tmp/ws-env"]

      assert Plain.agent_defaults(workspace_paths: ["/tmp/ws-opts"])["workspacePaths"] ==
               ["/tmp/ws-opts"]
    end

    test ":knowledge_paths reads :knowledge_paths first" do
      Application.put_env(:super_pi, :workspace_paths, ["/tmp/ws-env"])
      assert Knowledge.agent_defaults()["workspacePaths"] == ["/tmp/ws-env"]

      Application.put_env(:super_pi, :knowledge_paths, ["/tmp/vault"])
      assert Knowledge.agent_defaults()["workspacePaths"] == ["/tmp/vault"]
    end

    test "a workspace map is copied to the agent, and a harness without one has none" do
      assert Declared.agent_defaults()["workspace"] == %{"kind" => "none", "network" => false}
      refute Map.has_key?(Plain.agent_defaults(), "workspace")
    end
  end

  describe "tools" do
    test ":all gives the whole active catalog" do
      assert tool_names(Plain.agent_defaults()) ==
               Enum.map(SuperPi.Tools.active_llm_tools(), & &1["name"])
    end

    test "{:only, names} keeps those, {:except, names} drops those" do
      assert tool_names(Declared.agent_defaults()) == ["grep", "read"]

      names = tool_names(Knowledge.agent_defaults())
      assert "read" in names
      assert names -- ["bash", "write", "edit"] == names
    end

    test "resolve_tools/1 ignores a name that is not in the catalog" do
      assert Defaults.resolve_tools({:only, ["read", "no_such_tool"]}) |> Enum.map(& &1["name"]) ==
               ["read"]
    end
  end

  describe "system sections" do
    test "are the declared prompt, or the harness name when there is none" do
      assert Declared.agent_defaults()["systemSections"] ==
               [%{"id" => "core", "content" => "You are declared."}]

      assert Plain.agent_defaults()["systemSections"] == [%{"id" => "core", "content" => "Plain"}]
    end

    test "custom sections from opts replace the prompt, and an empty list does not" do
      custom = [%{"id" => "x", "content" => "custom"}]

      assert Declared.agent_defaults(system_sections: custom)["systemSections"] == custom

      assert Declared.agent_defaults(system_sections: [])["systemSections"] ==
               [%{"id" => "core", "content" => "You are declared."}]
    end
  end

  describe "plugins" do
    test "configure_agent/2 of each plugin runs, and gets the caller's opts" do
      agent = Tagged.agent_defaults(effort: "low")

      assert agent["seenOptions"] == [effort: "low"]
    end
  end

  describe "model_route/0" do
    test "lists the configured models, and leaves out the others" do
      assert Defaults.model_route() == []

      Application.put_env(:super_pi, :planning_model, "planner-model")
      assert Defaults.model_route() == [planning_model: "planner-model"]

      Application.put_env(:super_pi, :implementation_model, "builder-model")

      assert Defaults.model_route() ==
               [planning_model: "planner-model", implementation_model: "builder-model"]
    end

    test "ignores a value that is not a string" do
      Application.put_env(:super_pi, :planning_model, :atom)
      assert Defaults.model_route() == []
    end
  end

  describe "capabilities/1" do
    test "summarises the declaration" do
      capabilities = Defaults.capabilities(Declared)

      assert %{
               "id" => "defaults-declared",
               "name" => "Declared",
               "description" => "Declares every setting",
               "plugins" => ["todo"],
               "tools" => %{"only" => ["read", "grep"]},
               "workspace" => "none",
               "network" => false,
               "effort" => "high",
               "mode" => "plan",
               "maxMode" => "accept-edits"
             } = capabilities

      assert %{"currentModeId" => "plan"} = capabilities["sessionModes"]
    end

    test "uses the same fallbacks as build/2" do
      capabilities = Defaults.capabilities(Plain)

      assert %{
               "tools" => "all",
               "workspace" => "local",
               "network" => true,
               "effort" => "medium",
               "mode" => "accept-edits",
               "maxMode" => "accept-edits",
               "plugins" => []
             } = capabilities
    end

    test "names the exclusions of an {:except, names} loadout" do
      assert Defaults.capabilities(Knowledge)["tools"] == %{"except" => ["bash", "write", "edit"]}
    end
  end
end
