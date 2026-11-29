defmodule SuperPi.CLIArgsTest do
  @moduledoc """
  `SuperPi.CLI` argument parsing and the commands that need no model turn or terminal: help,
  catalogs, `mcp`, `plugin`, `remote-control`, output formats and flag values. The session paths
  (`run`, `chat`, `--continue`, workflows) are in `cli_test.exs` and `cli_interactive_test.exs`.
  """
  use SuperPi.DataCase, async: false

  alias SuperPi.CLI
  alias SuperPi.Durable.Storage
  alias SuperPi.TestSupport.Faults

  setup do
    Process.flag(:trap_exit, true)
    dir = Path.join(System.tmp_dir!(), "cli_args_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)

    %{
      dir: dir,
      opts: [
        global_config_dir: dir,
        app_data_dir: dir,
        extensions: [],
        llm_responder: fn _p, _c -> {:ok, Faults.text_msg("pong")} end
      ]
    }
  end

  defp flags(argv) do
    {:run, flags, _positional} = CLI.parse_args(argv)
    flags
  end

  describe "parse_args/1: flags" do
    test "gives every flag a default" do
      assert {:run, flags, []} = CLI.parse_args([])

      assert %{
               add_dirs: [],
               agent: nil,
               continue: false,
               conversation: nil,
               dangerously_skip_permissions: false,
               disable_slash_commands: false,
               effort: nil,
               harness: nil,
               help: false,
               input_format: "text",
               json: false,
               json_schema: nil,
               mode: nil,
               model: nil,
               output_format: "text",
               print: nil,
               prompt: nil,
               prompt_interactive: nil,
               sandbox: false,
               settings: nil,
               workflow: nil
             } = flags
    end

    test "reads a value after the flag, or after an equals sign" do
      assert %{model: "m1"} = flags(["--model", "m1"])
      assert %{model: "m2"} = flags(["--model=m2"])

      assert %{output_format: "json", effort: "high"} =
               flags(["--output-format=json", "--effort", "high"])
    end

    test "reads boolean flags without a value" do
      assert %{continue: true, sandbox: true, json: true} =
               flags(["--continue", "--sandbox", "--json"])

      assert %{dangerously_skip_permissions: true} = flags(["--dangerously-skip-permissions"])
      assert %{disable_slash_commands: true} = flags(["--disable-slash-commands"])
    end

    test "reads the short aliases" do
      assert %{harness: "planner"} = flags(["-H", "planner"])
      assert %{print: "hello"} = flags(["-p", "hello"])
      assert %{prompt_interactive: "start"} = flags(["-i", "start"])
      assert %{continue: true} = flags(["-c"])
      assert %{help: true} = flags(["-h"])
    end

    test "keeps every --add-dir in order" do
      assert %{add_dirs: ["/a", "/b", "/c"]} =
               flags(["--add-dir", "/a", "--add-dir=/b", "--add-dir", "/c"])
    end

    test "reads --conversation as an integer" do
      assert %{conversation: 42} = flags(["--conversation", "42"])
    end

    test "a value that is missing at the end of the line does not crash" do
      assert {:run, _flags, _} = CLI.parse_args(["--model"])
      assert {:run, _flags, _} = CLI.parse_args(["-p"])
    end

    test "the last of a repeated flag wins" do
      assert %{model: "second"} = flags(["--model", "first", "--model", "second"])
    end

    test "--help and -h select help" do
      assert %{help: true} = flags(["--help"])
    end
  end

  describe "parse_args/1: positional arguments" do
    test "words that are not flags are the prompt" do
      assert {:run, _flags, ["fix", "the", "bug"]} = CLI.parse_args(["fix", "the", "bug"])
    end

    test "flags and words may be mixed" do
      assert {:run, %{model: "m"}, ["fix", "it"]} = CLI.parse_args(["fix", "--model", "m", "it"])
    end

    test "an unknown flag stays in the prompt" do
      assert {:run, _flags, ["--unknown", "x"]} = CLI.parse_args(["--unknown", "x"])
    end

    test "everything after -- is the prompt, even a known flag" do
      assert {:run, %{model: nil}, ["--model", "x"]} = CLI.parse_args(["--", "--model", "x"])

      assert {:run, %{model: "m"}, ["a", "--sandbox"]} =
               CLI.parse_args(["--model", "m", "--", "a", "--sandbox"])
    end

    test "an unknown short flag stays in the prompt" do
      assert {:run, _flags, ["-z"]} = CLI.parse_args(["-z"])
    end
  end

  describe "parse_args/1: subcommands" do
    test "single words" do
      for word <- ~w(agent agents models harness harnesses changelog help chat) do
        assert {:subcommand, ^word, [], _flags} = CLI.parse_args([word]), word
      end
    end

    test "run takes the rest as its arguments" do
      assert {:subcommand, "run", ["say", "hi"], _} = CLI.parse_args(["run", "say", "hi"])
      assert {:subcommand, "run", [], _} = CLI.parse_args(["run"])
    end

    test "mcp, plugin and remote-control need a known action to count as a subcommand" do
      assert {:subcommand, "mcp", ["list"], _} = CLI.parse_args(["mcp", "list"])

      assert {:subcommand, "mcp", ["add", "n", "cmd"], _} =
               CLI.parse_args(["mcp", "add", "n", "cmd"])

      assert {:subcommand, "plugin", ["validate", "p"], _} =
               CLI.parse_args(["plugin", "validate", "p"])

      assert {:subcommand, "plugins", ["list"], _} = CLI.parse_args(["plugins", "list"])

      assert {:subcommand, "remote-control", ["start"], _} =
               CLI.parse_args(["remote-control", "start"])

      for argv <- [["mcp", "frobnicate"], ["plugin", "x"], ["remote-control", "x"]] do
        assert {:run, _, ^argv} = CLI.parse_args(argv)
      end
    end

    test "the bare words mcp, plugin, plugins and remote-control print usage" do
      for word <- ~w(mcp plugin plugins remote-control) do
        assert {:subcommand, ^word, [], _} = CLI.parse_args([word]), word
      end
    end

    test "help of a topic is a subcommand, help of anything else is a prompt" do
      assert {:subcommand, "help", ["mcp"], _} = CLI.parse_args(["help", "mcp"])
      assert {:subcommand, "help", ["models"], _} = CLI.parse_args(["help", "models"])
      assert {:run, _, ["help", "me", "please"]} = CLI.parse_args(["help", "me", "please"])
    end

    test "a subcommand word inside a longer prompt is a prompt" do
      assert {:run, _, ["models", "are", "great"]} = CLI.parse_args(["models", "are", "great"])
      assert {:run, _, ["chat", "about", "it"]} = CLI.parse_args(["chat", "about", "it"])
    end

    test "flags still apply to a subcommand" do
      assert {:subcommand, "plugin", ["list"], %{json: true}} =
               CLI.parse_args(["plugin", "list", "--json"])
    end
  end

  describe "run/2: help and catalogs" do
    test "help prints the usage, for the word, --help and -h" do
      for argv <- [["help"], ["--help"], ["-h"]] do
        assert {0, text} = CLI.run(argv)
        assert text == CLI.help_text()
      end
    end

    test "the usage lists the commands and the flags" do
      text = CLI.help_text()
      assert text =~ "Usage: super-pi"

      for flag <-
            ~w(--harness --print --continue --conversation --model --mode --workflow --output-format),
          do: assert(text =~ flag)

      for command <- ~w(harnesses models mcp plugin remote-control), do: assert(text =~ command)
    end

    test "models lists the catalog, marking one that is not configured" do
      assert {0, text} = CLI.run(["models"])
      lines = String.split(text, "\n", trim: true)
      catalog = SuperPi.AI.Providers.catalog()

      assert length(lines) == length(catalog)

      for model <- catalog do
        line = Enum.find(lines, &String.starts_with?(&1, model["id"]))
        assert line =~ model["label"]

        if model["available"],
          do: refute(line =~ "not configured"),
          else: assert(line =~ "#{model["provider"]}: not configured")
      end
    end

    test "harnesses lists each harness under a header" do
      for word <- ["harnesses", "harness", "agents", "agent"] do
        assert {0, text} = CLI.run([word])
        [header, separator | rows] = String.split(text, "\n")
        assert header =~ "HARNESS ID"
        assert header =~ "DESCRIPTION"
        assert separator =~ ~r/^-+$/
        assert length(rows) == length(SuperPi.Harness.list())

        for mod <- SuperPi.Harness.list(),
            do: assert(Enum.any?(rows, &(&1 =~ mod.id() and &1 =~ mod.description())))
      end
    end

    test "changelog names the version" do
      assert {0, "Super-Pi-BEAM v" <> _} = CLI.run(["changelog"])
    end
  end

  describe "catalogs for other interfaces" do
    test "models_catalog is the provider catalog" do
      assert CLI.models_catalog() == SuperPi.AI.Providers.catalog()
    end

    test "agents_catalog describes each harness with its capabilities" do
      catalog = CLI.agents_catalog()
      assert length(catalog) == length(SuperPi.Harness.list())

      for entry <- catalog do
        assert is_binary(entry["id"])
        assert is_binary(entry["description"])
      end
    end

    test "slash_commands names a command and a description each" do
      commands = CLI.slash_commands()

      assert Enum.all?(
               commands,
               &match?(%{"name" => "/" <> _, "description" => d} when is_binary(d), &1)
             )

      assert "/plan" in Enum.map(commands, & &1["name"])
    end

    test "default_extensions lists plugin modules, alone or with their options" do
      assert [_ | _] = extensions = CLI.default_extensions()

      assert Enum.all?(extensions, fn
               mod when is_atom(mod) -> true
               {mod, opts} when is_atom(mod) and is_list(opts) -> true
               _ -> false
             end)
    end
  end

  describe "run/2: mcp" do
    test "list shows a header and no rows when none is configured", %{opts: opts} do
      assert {0, "NAME   TYPE   STATUS   COMMAND/URL"} = CLI.run(["mcp", "list"], opts)
    end

    test "add stores a command server, remove deletes it", %{opts: opts} do
      assert {0, "Added MCP server fs"} =
               CLI.run(["mcp", "add", "fs", "npx", "-y", "server"], opts)

      assert {0, list} = CLI.run(["mcp", "list"], opts)
      assert list =~ "fs"
      assert list =~ "npx"

      assert {0, "Removed MCP server fs"} = CLI.run(["mcp", "remove", "fs"], opts)
      assert {1, "MCP server not found: fs"} = CLI.run(["mcp", "remove", "fs"], opts)
    end

    test "add treats an http(s) target as a url server", %{opts: opts} do
      assert {0, _} = CLI.run(["mcp", "add", "web", "https://example.com/mcp"], opts)
      assert {0, list} = CLI.run(["mcp", "list"], opts)
      assert list =~ "web"
      assert list =~ "https://example.com/mcp"
    end

    test "disable and enable change the status", %{opts: opts} do
      CLI.run(["mcp", "add", "fs", "echo"], opts)

      assert {0, "Disabled MCP server fs"} = CLI.run(["mcp", "disable", "fs"], opts)
      assert {0, disabled} = CLI.run(["mcp", "list"], opts)
      assert disabled =~ "disabled"

      assert {0, "Enabled MCP server fs"} = CLI.run(["mcp", "enable", "fs"], opts)
      assert {0, enabled} = CLI.run(["mcp", "list"], opts)
      refute enabled =~ "disabled"
    end

    test "the bare word prints the usage", %{opts: opts} do
      assert {0, "Usage: super-pi mcp " <> actions} = CLI.run(["mcp"], opts)
      assert actions =~ "add"
      assert actions =~ "remove"
    end

    test "an action without its argument prints the usage", %{opts: opts} do
      assert {0, "Usage: super-pi mcp" <> _} = CLI.run(["mcp", "add"], opts)
      assert {0, "Usage: super-pi mcp" <> _} = CLI.run(["mcp", "add", "only-name"], opts)
      assert {0, "Usage: super-pi mcp" <> _} = CLI.run(["mcp", "remove"], opts)
    end
  end

  describe "run/2: plugin" do
    # A plugin is a directory `plugins/<id>/plugin.json` under the global config directory.
    defp install_plugin(dir, id, manifest \\ %{"name" => "A plugin"}) do
      path = Path.join([dir, "plugins", id])
      File.mkdir_p!(path)
      File.write!(Path.join(path, "plugin.json"), Jason.encode!(manifest))
      path
    end

    test "list is empty when no plugin is installed", %{opts: opts} do
      assert {0, ""} = CLI.run(["plugin", "list"], opts)
      assert {0, "[]"} = CLI.run(["plugin", "list", "--json"], opts)
    end

    test "list names each plugin with its state, in order", %{opts: opts, dir: dir} do
      install_plugin(dir, "zeta")
      install_plugin(dir, "alpha", %{"disabled" => true})
      File.mkdir_p!(Path.join([dir, "plugins", "no-manifest"]))

      assert {0, "alpha (disabled)\nzeta (enabled)"} = CLI.run(["plugin", "list"], opts)
    end

    test "list --json carries the name, the state and the path", %{opts: opts, dir: dir} do
      path = install_plugin(dir, "alpha", %{"name" => "Alpha plugin"})

      assert {0, json} = CLI.run(["plugin", "list", "--json"], opts)

      assert [%{"id" => "alpha", "name" => "Alpha plugin", "enabled" => true, "path" => ^path}] =
               Jason.decode!(json)
    end

    test "plugins is an alias of plugin", %{opts: opts, dir: dir} do
      install_plugin(dir, "alpha")
      assert CLI.run(["plugins", "list"], opts) == CLI.run(["plugin", "list"], opts)
    end

    test "disable then enable an installed plugin", %{opts: opts, dir: dir} do
      install_plugin(dir, "alpha")

      assert {0, "Disabled plugin alpha"} = CLI.run(["plugin", "disable", "alpha"], opts)
      assert {0, "alpha (disabled)"} = CLI.run(["plugin", "list"], opts)

      assert {0, "Enabled plugin alpha"} = CLI.run(["plugin", "enable", "alpha"], opts)
      assert {0, "alpha (enabled)"} = CLI.run(["plugin", "list"], opts)
    end

    test "enabling overrides a manifest that disables the plugin", %{opts: opts, dir: dir} do
      install_plugin(dir, "alpha", %{"disabled" => true})
      assert {0, "Enabled plugin alpha"} = CLI.run(["plugin", "enable", "alpha"], opts)
      assert {0, "alpha (enabled)"} = CLI.run(["plugin", "list"], opts)
    end

    test "validate accepts a plugin directory", %{opts: opts, dir: dir} do
      path = install_plugin(dir, "alpha", %{"name" => "Alpha plugin"})

      assert {0, json} = CLI.run(["plugin", "validate", path], opts)
      assert %{"valid" => true, "name" => "Alpha plugin", "errors" => []} = Jason.decode!(json)
    end

    test "validate reports a manifest that is not an object or not JSON", %{opts: opts, dir: dir} do
      path = install_plugin(dir, "alpha")
      File.write!(Path.join(path, "plugin.json"), "[1]")
      assert {1, json} = CLI.run(["plugin", "validate", path], opts)
      assert %{"valid" => false, "errors" => [error]} = Jason.decode!(json)
      assert error =~ "must be a JSON object"

      File.write!(Path.join(path, "plugin.json"), "{broken")
      assert {1, json} = CLI.run(["plugin", "validate", path], opts)
      assert %{"valid" => false, "errors" => [error]} = Jason.decode!(json)
      assert error =~ "Invalid JSON"
    end

    test "validate reports a path that is not a plugin", %{opts: opts, dir: dir} do
      assert {1, json} = CLI.run(["plugin", "validate", Path.join(dir, "missing")], opts)
      assert %{"valid" => false, "errors" => [error]} = Jason.decode!(json)
      assert error =~ "Cannot read plugin.json"
    end

    test "the bare word prints the usage", %{opts: opts} do
      assert {0, "Usage: super-pi plugin " <> _} = CLI.run(["plugin"], opts)
      assert {0, "Usage: super-pi plugin " <> _} = CLI.run(["plugin", "enable"], opts)
    end
  end

  describe "run/2: remote-control" do
    test "status says stopped when no server runs" do
      assert {1, json} = CLI.run(["remote-control", "status"])
      assert %{"daemon" => "super_pi_rpc", "status" => "stopped"} = Jason.decode!(json)
    end

    test "start opens a server on a free port" do
      assert {0, json} = CLI.run(["remote-control", "start"])

      assert %{"daemon" => "super_pi_rpc", "status" => "started", "port" => port} =
               Jason.decode!(json)

      assert is_integer(port) and port > 0

      assert {:ok, sock} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false], 1_000)
      :gen_tcp.close(sock)
    end

    test "the bare word prints the usage" do
      assert {0, "Usage: super-pi remote-control " <> _} = CLI.run(["remote-control"])
    end
  end

  describe "run/2: output formats of a prompt" do
    test "text prints the reply", %{opts: opts} do
      assert {0, "pong"} = CLI.run(["-p", "ping"], opts)
    end

    test "json prints the message as one object", %{opts: opts} do
      assert {0, json} = CLI.run(["-p", "ping", "--output-format", "json"], opts)
      assert %{"role" => "assistant", "content" => [%{"text" => "pong"}]} = Jason.decode!(json)
    end

    test "stream-json wraps the message in a result", %{opts: opts} do
      assert {0, json} = CLI.run(["-p", "ping", "--output-format", "stream-json"], opts)
      assert %{"type" => "result", "data" => %{"role" => "assistant"}} = Jason.decode!(json)
    end

    test "a failed turn exits 1 and reports the error in the chosen format", %{opts: opts} do
      opts = Keyword.put(opts, :llm_responder, fn _p, _c -> {:error, "provider down"} end)

      assert {1, text} = CLI.run(["-p", "ping"], opts)
      assert text =~ "provider down" or text =~ "error"

      assert {1, json} = CLI.run(["-p", "ping", "--output-format", "json"], opts)
      assert %{"error" => error} = Jason.decode!(json)
      assert error =~ "provider down"
    end

    test "the words after the flags are the prompt when -p is not used", %{opts: opts} do
      assert {0, "pong"} = CLI.run(["say", "ping"], opts)
    end

    test "--prompt is the same as -p", %{opts: opts} do
      assert {0, "pong"} = CLI.run(["--prompt", "ping"], opts)
    end

    test "an unknown harness is an error that tells how to list them", %{opts: opts} do
      assert {1, message} = CLI.run(["-p", "ping", "--harness", "no-such"], opts)
      assert message =~ "Unknown harness: no-such"
      assert message =~ "harnesses"
    end

    test "the old --agent values select a harness", %{opts: opts} do
      assert {0, "pong"} = CLI.run(["-p", "ping", "--agent", "self"], opts)
      assert {0, "pong"} = CLI.run(["-p", "ping", "--agent", "research"], opts)
    end

    test "--conversation continues an existing conversation", %{opts: opts} do
      conv = Storage.create_conversation!()
      assert {0, "pong"} = CLI.run(["-p", "again", "--conversation", "#{conv.id}"], opts)

      entries =
        Repo.all(
          from(e in SuperPi.Durable.Schemas.Entry,
            where: e.conversation_id == ^conv.id and e.kind == "pi.message"
          )
        )

      assert Enum.any?(entries, &(inspect(&1.data) =~ "again"))
    end
  end

  describe "run/2: flag values that take JSON" do
    test "--settings accepts inline JSON", %{opts: opts} do
      assert {0, "pong"} = CLI.run(["-p", "ping", "--settings", ~s({"permissions":{}})], opts)
    end

    test "--settings accepts a file", %{opts: opts, dir: dir} do
      path = Path.join(dir, "settings.json")
      File.write!(path, ~s({"permissions":{}}))
      assert {0, "pong"} = CLI.run(["-p", "ping", "--settings", path], opts)
    end

    test "--settings that is neither JSON nor a file is ignored", %{opts: opts} do
      assert {0, "pong"} = CLI.run(["-p", "ping", "--settings", "not json and not a file"], opts)
    end

    test "--settings with a file that holds no object is ignored", %{opts: opts, dir: dir} do
      path = Path.join(dir, "list.json")
      File.write!(path, "[1,2]")
      assert {0, "pong"} = CLI.run(["-p", "ping", "--settings", path], opts)
    end

    test "--json-schema accepts inline JSON and a file", %{opts: opts, dir: dir} do
      schema = ~s({"type":"object"})
      assert {0, _} = CLI.run(["-p", "ping", "--json-schema", schema], opts)

      path = Path.join(dir, "schema.json")
      File.write!(path, schema)
      assert {0, _} = CLI.run(["-p", "ping", "--json-schema", path], opts)
    end

    test "--json-schema that cannot be read is ignored", %{opts: opts} do
      assert {0, _} = CLI.run(["-p", "ping", "--json-schema", "nope"], opts)
    end
  end
end
