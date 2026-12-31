defmodule SuperPi.MixProject do
  use Mix.Project

  @version "0.4.0"
  @source_url "https://github.com/oleksandr/super-pi-beam"

  def project do
    [
      app: :super_pi,
      version: @version,
      elixir: "~> 1.18",
      elixirc_paths: elixirc_paths(Mix.env()),
      # The test kit (lib/super_pi/testing) calls ExUnit, which is not an application of this
      # project and is not in a release.
      elixirc_options: [
        no_warn_undefined: [ExUnit.Assertions, ExUnit.Callbacks, ExUnit.AssertionError]
      ],
      start_permanent: Mix.env() == :prod,
      aliases: aliases(),
      test_coverage: [summary: [threshold: 87]],
      deps: deps(),
      dialyzer: dialyzer(),
      description:
        "Durable, crash-resilient general-purpose agent framework for Elixir and the BEAM.",
      package: package(),
      docs: docs(),
      homepage_url: @source_url,
      source_url: @source_url,
      releases: [
        super_pi: [
          include_executables_for: [:unix],
          applications: [runtime_tools: :permanent]
        ]
      ]
    ]
  end

  def application do
    [
      extra_applications: [:logger, :crypto, :runtime_tools],
      mod: {SuperPi.Application, []}
    ]
  end

  # `test/fixtures/sample_harness` holds a harness that `HarnessCase` tests as a host app would.
  defp elixirc_paths(:test), do: ["lib", "test/support", "test/fixtures/sample_harness"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      # Durable Storage & State Machines
      {:ecto_sql, "~> 3.12"},
      {:ecto_sqlite3, "~> 0.17"},
      {:postgrex, "~> 0.19"},
      {:oban, "~> 2.18"},
      {:fsmx, "~> 0.5"},
      {:jsonpatch, "~> 2.2"},
      {:libgraph, "~> 0.16"},
      {:uniq, "~> 0.6"},

      # HTTP, Streaming LLM, & JSON
      {:req, "~> 0.5"},
      {:finch, "~> 0.19"},
      {:bandit, "~> 1.6"},
      {:plug, "~> 1.16"},
      {:jason, "~> 1.4"},
      {:floki, "~> 0.37"},
      {:tzdata, "~> 1.2"},
      {:jaxon, "~> 2.0"},
      {:nimble_options, "~> 1.1"},

      # Safe Execution Environment & Native Rustler NIF
      {:exile, "~> 0.10"},
      {:muontrap, "~> 2.0"},
      {:rustler, "~> 0.35", runtime: false},

      # TUI, PubSub, Cluster, & Telemetry
      {:owl, "~> 0.12"},
      {:phoenix_pubsub, "~> 2.1"},
      {:telemetry, "~> 1.3"},
      {:libcluster, "~> 3.4"},
      {:horde, "~> 0.9"},
      {:telemetry_metrics, "~> 1.0"},
      {:telemetry_metrics_prometheus_core, "~> 1.2"},
      {:opentelemetry_api, "~> 1.4"},
      {:opentelemetry, "~> 1.5"},
      {:opentelemetry_exporter, "~> 1.8"},

      # Testing & Property-Based Verification
      {:stream_data, "~> 1.1", only: [:dev, :test]},

      # Linting & Documentation
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.2", only: [:dev], runtime: false},
      {:ex_doc, "~> 0.37", only: :dev, runtime: false}
    ]
  end

  defp package do
    [
      name: :super_pi,
      licenses: ["MIT"],
      files: ~w(lib guides priv/repo .formatter.exs mix.exs README* LICENSE* CHANGELOG*),
      links: %{
        "GitHub" => @source_url,
        "Changelog" => "#{@source_url}/blob/main/CHANGELOG.md"
      }
    ]
  end

  defp docs do
    [
      main: "readme",
      source_ref: "v#{@version}",
      source_url: @source_url,
      extras: [
        "README.md": [title: "Overview"],
        "guides/interfaces.md": [title: "Interfaces & Protocols"],
        "guides/harnesses-and-plugins.md": [title: "Harnesses, Plugins & Capabilities"],
        "guides/configuration-and-security.md": [title: "Configuration, Providers & Security"],
        "guides/deployment-and-operations.md": [title: "Deployment, Clustering & Operations"],
        "CHANGELOG.md": [title: "Changelog"]
      ],
      groups_for_extras: [
        Guides: ~r/guides\/.*/
      ],
      groups_for_modules: [
        "Core Runtime & State Machine": [
          SuperPi.Application,
          SuperPi.Conversation.Machine,
          SuperPi.Conversation.Locator,
          SuperPi.Conversation.Placement,
          SuperPi.Conversation.RegistryWatch,
          SuperPi.Cluster,
          SuperPi.Drain,
          SuperPi.Config,
          SuperPi.Auth,
          SuperPi.Clock,
          SuperPi.Id,
          SuperPi.Telemetry
        ],
        "Durable Storage & Context": [
          SuperPi.Repo,
          SuperPi.Durable.Storage,
          SuperPi.Durable.Doc,
          SuperPi.Durable.DocCache,
          SuperPi.Durable.DeferredFlusher,
          SuperPi.Durable.Context,
          SuperPi.Durable.TaskEngine,
          SuperPi.Durable.Submissions,
          SuperPi.Durable.Lease,
          SuperPi.Durable.Invariants,
          SuperPi.Compaction,
          SuperPi.Artifacts,
          SuperPi.CodeMode.Journal
        ],
        "AI Providers & Streaming": ~r/^SuperPi\.AI/,
        "Interfaces & Events": ~r/^SuperPi\.(Gateway|RPC|ACP|MCP|Event|UI|TUI)/,
        "Execution, Sandboxing & Tools":
          ~r/^SuperPi\.(Env|Command|Tools|BuiltinTools|PluginTools|Workspace|GitInspection|ExecutionMode|SessionModes)/,
        "Harnesses, Extensions & Plugins":
          ~r/^SuperPi\.(Harness|Extension|Plugins|Discovery|Workflow|Triggers|CLI)/,
        "Web, Memory, Scheduling & Workers": ~r/^SuperPi\.(Web|Memory|Schedule|Workers)/,
        "Testing Kit": ~r/^SuperPi\.Testing/
      ]
    ]
  end

  defp aliases do
    [
      setup: ["deps.get", "ecto.setup"],
      "ecto.setup": ["ecto.create", "ecto.migrate"],
      "ecto.reset": ["ecto.drop", "ecto.setup"],
      test: ["ecto.create --quiet", "ecto.migrate --quiet", "test"],
      lint: [
        "compile --warnings-as-errors",
        "format --check-formatted",
        "credo --only warning",
        "cmd mkdir -p priv/plts",
        "dialyzer"
      ],
      "lint:quick": [
        "compile --warnings-as-errors",
        "format --check-formatted",
        "credo --only warning"
      ]
    ]
  end

  defp dialyzer do
    [
      plt_core_path: "priv/plts",
      # The test kit calls ExUnit.
      plt_add_apps: [:ex_unit],
      plt_file: {:no_warn, "priv/plts/dialyzer.plt"}
    ]
  end
end
