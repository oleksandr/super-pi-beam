defmodule SuperPi.Application do
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    SuperPi.Cluster.validate!()
    SuperPi.Config.init()
    SuperPi.RuntimeOverrides.get()
    SuperPi.Durable.Doc.ensure_ets!()
    SuperPi.Durable.DeferredFlusher.ensure_pending_ets!()
    SuperPi.MCP.Manager.create_tables()

    gateway_children =
      if Application.get_env(:super_pi, :start_gateway, false) do
        [
          {SuperPi.Gateway.Server,
           port: Application.get_env(:super_pi, :gateway_port, 4000),
           ip: Application.get_env(:super_pi, :gateway_ip, {127, 0, 0, 1})}
        ]
      else
        []
      end

    children =
      [
        SuperPi.Repo.active_repo(),
        SuperPi.Repo.Migrator,
        {Phoenix.PubSub, name: SuperPi.PubSub},
        # Event subscriptions: the process group of the watchers, the replay ring, and the
        # supervisor of the buffering processes (see SuperPi.Event).
        %{id: SuperPi.EventWatchers, start: {:pg, :start_link, [SuperPi.EventWatchers]}},
        SuperPi.Event.Replay,
        {DynamicSupervisor, strategy: :one_for_one, name: SuperPi.EventSubscriptionSupervisor},
        # Process groups across the connected nodes (UI broker).
        SuperPi.UI.Broker,
        SuperPi.UI.Pending,
        SuperPi.AI.Providers.OpenAI.Auth,
        SuperPi.Durable.DocCache,
        {Registry, keys: :unique, name: SuperPi.Registry},
        {DynamicSupervisor, strategy: :one_for_one, name: SuperPi.FileLockSupervisor}
      ] ++
        SuperPi.Cluster.children() ++
        [
          {Finch, name: SuperPi.MCPFinch},
          {DynamicSupervisor, strategy: :one_for_one, name: SuperPi.MCPClientSupervisor},
          {Task.Supervisor, name: SuperPi.ToolTaskSupervisor},
          # Agent-controlled egress (`web_fetch`) gets its own pool, apart from LLM traffic.
          {Finch,
           name: SuperPi.WebFinch,
           pools: %{default: [size: 25, conn_opts: [transport_opts: [timeout: 10_000]]]}},
          {TelemetryMetricsPrometheus.Core,
           name: SuperPi.Telemetry.reporter_name(), metrics: SuperPi.Telemetry.metrics()},
          SuperPi.Durable.DeferredFlusher,
          {Oban, oban_config()}
        ] ++ gateway_children ++ [machine_tree()]

    opts = [strategy: :rest_for_one, name: SuperPi.Supervisor]
    Supervisor.start_link(children, opts)
  end

  @doc false
  # The Oban config. With `config :super_pi, :invariant_check, true` the cron plugin also
  # runs `SuperPi.Workers.InvariantWorker` (off by default).
  @spec oban_config() :: keyword()
  def oban_config do
    config = Application.fetch_env!(:super_pi, Oban)

    if Application.get_env(:super_pi, :invariant_check, false) do
      entry = {SuperPi.Workers.InvariantWorker.cron(), SuperPi.Workers.InvariantWorker}
      plugins = config |> Keyword.get(:plugins) |> List.wrap()

      plugins =
        if Enum.any?(plugins, &match?({Oban.Plugins.Cron, _}, &1)) do
          Enum.map(plugins, fn
            {Oban.Plugins.Cron, opts} ->
              {Oban.Plugins.Cron, Keyword.update(opts, :crontab, [entry], &(&1 ++ [entry]))}

            other ->
              other
          end)
        else
          plugins ++ [{Oban.Plugins.Cron, crontab: [entry]}]
        end

      Keyword.put(config, :plugins, plugins)
    else
      config
    end
  end

  # The machines have their own subtree, last in the `:rest_for_one` chain. Nothing is started after
  # it, so a failure here restarts no other child (MCP, Oban, the gateway). A failure of an earlier
  # child (the repo, say) still restarts it, which is right: machines depend on those.
  #
  # The restart budget of a supervisor is shared by all its children. Horde cannot give one budget
  # per conversation, so the budget is large and the per-conversation bound is the durable task:
  # after `restart_limit` (5) resumes it fails, and the machine stops crashing. One conversation
  # therefore uses a few restarts of a budget that only hundreds of crash loops can use up.
  # The registry comes first: a registry that restarts alone would drop the names of live machines.
  @machine_restarts 1_000
  @machine_restart_window_s 5

  defp machine_tree do
    children = [
      # The registry notifies its listener of each change. The listener must run before the registry.
      SuperPi.Conversation.RegistryWatch,
      # One machine per conversation in the whole cluster (see SuperPi.Conversation.Locator).
      {Horde.Registry,
       name: SuperPi.ConversationRegistry,
       keys: :unique,
       members: :auto,
       listeners: [SuperPi.Conversation.RegistryWatch]},
      {Horde.DynamicSupervisor,
       name: SuperPi.MachineSupervisor,
       strategy: :one_for_one,
       members: :auto,
       distribution_strategy: SuperPi.Conversation.Placement,
       max_restarts: @machine_restarts,
       max_seconds: @machine_restart_window_s},
      {DynamicSupervisor,
       strategy: :one_for_one,
       name: SuperPi.LocalMachineSupervisor,
       max_restarts: @machine_restarts,
       max_seconds: @machine_restart_window_s}
    ]

    %{
      id: SuperPi.MachineTree,
      start:
        {Supervisor, :start_link,
         [children, [strategy: :rest_for_one, name: SuperPi.MachineTree]]},
      type: :supervisor
    }
  end

  # SIGTERM stops the application. Before the supervision tree goes down, stop taking new work and
  # let the running turns finish (see SuperPi.Drain).
  @impl true
  def prep_stop(state) do
    if Application.get_env(:super_pi, :drain_on_stop, true), do: SuperPi.Drain.drain()
    state
  end
end
