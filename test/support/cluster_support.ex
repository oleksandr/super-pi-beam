defmodule SuperPi.ClusterSupport do
  @moduledoc """
  Starts peer nodes that run the whole application against the shared PostgreSQL, and the small
  helpers that run on them. Used by `test/super_pi/cluster_test.exs`.

  The test node is only a controller: it stops its own copy of the application, so it is not a
  member of the cluster and does not host conversations. All database work goes through the peers.

  ## Faults (`test/super_pi/cluster/*_test.exs`)

  A fault is injected from the controller, which stays connected to every peer through its hidden
  connections. The database stays reachable from every peer, so a fault cuts only the thing it
  names.

  | Function | Effect |
  |---|---|
  | `partition/2` | Cuts the Erlang distribution between two peers and blocks a reconnect. |
  | `heal/0` | Undoes every partition and reconnects the peers. |
  | `pause/1`, `resume/1` | `SIGSTOP` and `SIGCONT` to the OS process of a peer. |
  | `kill/1` | `SIGKILL` to the OS process of a peer. |
  | `terminate/1` | `SIGTERM` to the OS process of a peer (the node drains, then stops). |

  A partition changes the cookie that each side uses for the other, then disconnects. The
  handshake fails in both directions, so neither side can reconnect (also not through Horde or
  the transitive connections of a third node). `heal/0` sets the cookie back and connects.
  The peers run with `prevent_overlapping_partitions false`, so a cut of one link stays one cut
  (`global` would otherwise disconnect a third link). The fault tier also starts the peers with a
  stdin and stdout control channel, so `:peer` does not end a node whose distribution link timed
  out during a pause.

  `start_cluster/2` starts peers that run a scripted model (`SuperPi.ClusterSupport.Script`) and
  the ledger tool of `SuperPi.Testing.LedgerTool`, with a gate that a test opens and closes per
  node. The state of a peer (ledger, gate, fence counter) lives in named ETS tables of a
  long-lived process, so it survives the process of one `:erpc` call.
  """

  @cookie ~c"super_pi_cluster_test"
  # Kernel tick time of the peers of a fault scenario. A paused or killed peer shows as down to the
  # others after 0.75 to 1.25 ticks. The controller runs with the same value (Makefile).
  @ticktime_s 8
  @partitions {__MODULE__, :partitions}

  @doc """
  The test VM must be a hidden distributed node: a hidden node can call the peers without
  joining the cluster (Horde and `Node.list/0` ignore hidden connections). Start it with

      elixir --erl "-hidden" --name sp_ctl@127.0.0.1 --cookie super_pi_cluster_test -S mix test --only cluster
  """
  def ensure_distributed do
    unless Node.alive?() do
      raise "the cluster tests need a distributed test VM: " <>
              ~s(elixir --erl "-hidden" --name sp_ctl@127.0.0.1 --cookie super_pi_cluster_test -S mix test --only cluster ...)
    end

    :ok
  end

  @doc "Stops the application on the test node. It is a controller, not a member."
  def become_controller do
    Application.stop(:super_pi)
    :ok
  end

  @doc """
  Starts `count` peers with the application running, and connects them. Returns
  `[%{name: atom, node: node, peer: pid, os_pid: charlist}]`. `env` overrides application settings
  on every peer. Option `:net_ticktime` (seconds) sets the kernel tick time of the peers: a paused
  or killed node shows as down to the others after about that time. Option `:stdio` controls the
  peers through stdin and stdout, so they outlive a lost distribution link.
  """
  def start_peers(count, env \\ [], opts \\ []) do
    base_env = peer_env(env)

    ticktime_args =
      case Keyword.get(opts, :net_ticktime) do
        nil -> []
        seconds -> [~c"-kernel", ~c"net_ticktime", String.to_charlist(Integer.to_string(seconds))]
      end

    peers =
      for i <- 1..count do
        name = String.to_atom("sp#{i}_#{System.unique_integer([:positive])}")

        {:ok, peer, node} =
          %{
            name: name,
            host: ~c"127.0.0.1",
            longnames: true,
            args:
              [
                ~c"-setcookie",
                @cookie,
                # `global` would answer a cut between two nodes by disconnecting a third link to
                # make the partitions disjoint. A test wants to cut exactly the link it names.
                ~c"-kernel",
                ~c"prevent_overlapping_partitions",
                ~c"false"
              ] ++ ticktime_args ++ Enum.flat_map(:code.get_path(), &[~c"-pa", &1])
          }
          |> put_control_connection(opts)
          |> :peer.start_link()

        :ok = :erpc.call(node, Application, :put_all_env, [base_env])
        {:ok, _} = :erpc.call(node, Application, :ensure_all_started, [:super_pi], 120_000)
        :ok = :erpc.call(node, Logger, :configure, [[level: :warning]])
        :ok = :erpc.call(node, __MODULE__, :init_peer_state, [])
        %{name: name, node: node, peer: peer, os_pid: :erpc.call(node, :os, :getpid, [])}
      end

    # Connect them to each other. Horde and the process groups follow node events.
    nodes = Enum.map(peers, & &1.node)

    for a <- nodes, b <- nodes, a != b do
      :erpc.call(a, Node, :connect, [b])
    end

    peers
  end

  # Without an alternative connection `:peer` ends the node when the distribution link to it goes
  # down. A node that was paused for longer than the tick time must live on, so the fault tier
  # controls its peers through stdin and stdout (`stdio: true`).
  defp put_control_connection(spec, opts) do
    if Keyword.get(opts, :stdio, false), do: Map.put(spec, :connection, :standard_io), else: spec
  end

  def stop_peers(peers) do
    # A stopped process does not answer the stop request, and a partition must not outlive its test.
    for %{os_pid: os_pid} <- peers, do: signal("CONT", os_pid)
    :persistent_term.erase(@partitions)

    for %{peer: peer} <- peers do
      try do
        :peer.stop(peer)
      catch
        _, _ -> :ok
      end
    end

    :ok
  end

  # The settings of this node, with the pool changed from the test sandbox to the real pool.
  defp peer_env(extra) do
    super_pi =
      :super_pi
      |> Application.get_all_env()
      |> Keyword.put(:mcp_clients, false)
      |> Keyword.put(:auto_migrate, false)
      |> Keyword.put(:deferred_flush_interval_ms, 1_000)
      |> Keyword.put(:drain_on_stop, false)
      |> Keyword.put(:storage_backend, :postgres)
      |> Keyword.put(:ecto_repos, [SuperPi.Repo.Postgres])
      |> Keyword.update(SuperPi.Repo.Postgres, [], &Keyword.delete(&1, :pool))
      |> Keyword.update(
        Oban,
        [],
        &Keyword.merge(&1,
          engine: Oban.Engines.Basic,
          repo: SuperPi.Repo.Postgres,
          testing: :manual
        )
      )

    [
      super_pi: Keyword.merge(super_pi, extra),
      opentelemetry: Application.get_all_env(:opentelemetry)
    ]
  end

  @doc """
  Starts `count` peers for a fault scenario and waits until Horde has all of them as members.

  The model of every peer is `SuperPi.ClusterSupport.Script`, driven by `:script` (see there).
  Options: `:script` (map, default `%{}`), `:env` (more application settings, for example
  `task_lease_ms: 4_000`), `:net_ticktime` (see `start_peers/3`).
  """
  @spec start_cluster(pos_integer(), keyword()) :: [map()]
  def start_cluster(count, opts \\ []) do
    env =
      Keyword.merge(
        [
          mock_llm: true,
          cluster_script: Keyword.get(opts, :script, %{}),
          runtime_overrides: %{llm_responder: &SuperPi.ClusterSupport.Script.respond/2}
        ],
        Keyword.get(opts, :env, [])
      )

    peers =
      start_peers(count, env,
        net_ticktime: Keyword.get(opts, :net_ticktime, @ticktime_s),
        stdio: true
      )

    SuperPi.Testing.Wait.eventually(
      fn -> Enum.all?(peers, &(length(registry_members(&1)) == count)) end,
      timeout: 30_000,
      interval: 100,
      message: "Horde members to join"
    )

    peers
  end

  # --- Faults ---

  @doc """
  Cuts the distribution between peers `a` and `b` and blocks a reconnect. Returns when neither
  sees the other. Other links stay up, so `partition(owner, x)` and `partition(owner, y)` isolate
  `owner` from a three-node cluster. `heal/0` undoes it.

  Option `:unreachable` names a node that is paused (`pause/1`): it cannot run a call. Then only
  the other side changes its cookie. That is enough: the handshake needs both sides. The paused
  node then cannot rejoin when it resumes, until `heal/0`.
  """
  @spec partition(map() | node(), map() | node(), keyword()) :: :ok
  def partition(a, b, opts \\ []) do
    {na, nb} = {node_of(a), node_of(b)}
    skip = opts |> Keyword.get(:unreachable) |> node_of_or_nil()
    sides = Enum.reject([{na, nb}, {nb, na}], fn {x, _y} -> x == skip end)

    # Both sides refuse the other first, then the link is cut, so no attempt gets between the steps.
    # Each side uses its own wrong cookie: the handshake compares the cookie of one side with the
    # cookie that the other side holds for it, so the same wrong cookie on both sides would match.
    for {x, y} <- sides, do: true = :erpc.call(x, :erlang, :set_cookie, [y, :"blocked_by_#{x}"])
    for {x, y} <- sides, do: :erpc.call(x, :erlang, :disconnect_node, [y])

    :persistent_term.put(
      @partitions,
      Enum.uniq([{na, nb} | :persistent_term.get(@partitions, [])])
    )

    SuperPi.Testing.Wait.eventually(
      fn -> Enum.all?(sides, fn {x, y} -> y not in visible_nodes(x) end) end,
      timeout: 10_000,
      interval: 50,
      message: "#{na} and #{nb} to lose each other"
    )

    :ok
  end

  defp node_of_or_nil(nil), do: nil
  defp node_of_or_nil(peer), do: node_of(peer)

  @doc "Undoes every `partition/2`: restores the cookies, connects the nodes, and waits for the link."
  @spec heal() :: :ok
  def heal do
    pairs = :persistent_term.get(@partitions, [])
    :persistent_term.erase(@partitions)
    cookie = List.to_atom(@cookie)

    for {x, y} <- pairs do
      true = :erpc.call(x, :erlang, :set_cookie, [y, cookie])
      true = :erpc.call(y, :erlang, :set_cookie, [x, cookie])
    end

    reconnect(pairs)
  end

  @doc "Connects every pair of the peers (after `resume/1` of a node that the others dropped)."
  @spec connect_all([map()]) :: :ok
  def connect_all(peers) do
    nodes = Enum.map(peers, & &1.node)
    reconnect(for a <- nodes, b <- nodes, a < b, do: {a, b})
  end

  defp reconnect(pairs) do
    SuperPi.Testing.Wait.eventually(
      fn ->
        Enum.all?(pairs, fn {x, y} ->
          y in visible_nodes(x) or :erpc.call(x, Node, :connect, [y]) == true
        end)
      end,
      timeout: 20_000,
      interval: 100,
      message: "the partitioned nodes to reconnect"
    )

    :ok
  end

  @doc "`SIGSTOP` to the peer: the node keeps its state and answers nothing."
  @spec pause(map()) :: :ok
  def pause(%{os_pid: os_pid}), do: :ok = signal("STOP", os_pid)

  @doc "`SIGCONT` to a peer that `pause/1` stopped."
  @spec resume(map()) :: :ok
  def resume(%{os_pid: os_pid}), do: :ok = signal("CONT", os_pid)

  @doc "`SIGKILL` to the peer: the node ends at once, without a shutdown."
  @spec kill(map()) :: :ok
  def kill(%{os_pid: os_pid}), do: :ok = signal("KILL", os_pid)

  @doc "`SIGTERM` to the peer: the application drains (`SuperPi.Drain`), then the node stops."
  @spec terminate(map()) :: :ok
  def terminate(%{os_pid: os_pid}), do: :ok = signal("TERM", os_pid)

  @doc "Whether the OS process of the peer still exists."
  @spec os_alive?(map()) :: boolean()
  def os_alive?(%{os_pid: os_pid}), do: signal("0", os_pid) == :ok

  @doc "`heal/0` for cleanup: never raises (a node of a pair can be dead)."
  @spec heal_quietly() :: :ok
  def heal_quietly do
    heal()
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  @doc "`SIGCONT` for cleanup: never raises, also for a process that ended."
  @spec resume_quietly(map()) :: :ok
  def resume_quietly(%{os_pid: os_pid}) do
    signal("CONT", os_pid)
    :ok
  end

  defp signal(name, os_pid) do
    case System.cmd("kill", ["-" <> name, to_string(os_pid)], stderr_to_stdout: true) do
      {_, 0} -> :ok
      {output, _status} -> {:error, output}
    end
  end

  defp node_of(%{node: node}), do: node
  defp node_of(node) when is_atom(node), do: node

  @doc "The nodes that `peer` sees (a normal connection, not the hidden controller)."
  @spec visible_nodes(map() | node()) :: [node()]
  def visible_nodes(peer), do: :erpc.call(node_of(peer), Node, :list, [], 10_000)

  @doc "The Horde registry members that `peer` sees."
  @spec registry_members(map()) :: [node()]
  def registry_members(peer),
    do: :erpc.call(peer.node, SuperPi.Cluster, :status, [], 10_000)[:registry_members] || []

  # --- State of a peer: ledger, gate, fence counter ---

  @doc false
  # Runs on a peer. The tables belong to a process that outlives the `:erpc` call.
  def init_peer_state do
    parent = self()

    spawn(fn ->
      for {name, type} <- [
            cluster_gate: :set,
            cluster_ledger: :duplicate_bag,
            cluster_ledger_calls: :set,
            cluster_counters: :set
          ] do
        :ets.new(name, [:named_table, :public, type])
      end

      :ets.insert(:cluster_gate, {:open, true})
      send(parent, :peer_state_ready)

      receive do
        :never -> :ok
      end
    end)

    receive do
      :peer_state_ready -> :ok
    after
      5_000 -> raise "the state of the peer did not start"
    end

    :telemetry.attach(
      "cluster-fenced",
      [:super_pi, :task, :fenced],
      &__MODULE__.count_fenced/4,
      nil
    )

    :ok
  end

  @doc false
  def count_fenced(_event, _measurements, %{source: source}, _config),
    do: :ets.update_counter(:cluster_counters, {:fenced, source}, 1, {{:fenced, source}, 0})

  @doc """
  How often a machine on `peer` was fenced (lost its task lease), per source: `:task`, `:entry` or
  `:heartbeat`. The counter lives on the peer, so a node that ended loses it.
  """
  @spec fenced(map()) :: %{optional(atom()) => non_neg_integer()}
  def fenced(peer) do
    :erpc.call(peer.node, :ets, :match_object, [:cluster_counters, {{:fenced, :_}, :_}], 10_000)
    |> Map.new(fn {{:fenced, source}, count} -> {source, count} end)
  end

  @doc """
  Opens or closes the gate of `peer`. While it is closed, the first model call of a turn on that
  node waits (`SuperPi.ClusterSupport.Script`). The gate is open when a peer starts.
  """
  @spec set_gate(map(), boolean()) :: :ok
  def set_gate(peer, open?) when is_boolean(open?) do
    true = :erpc.call(peer.node, :ets, :insert, [:cluster_gate, {:open, open?}], 10_000)
    :ok
  end

  @doc "The ledger records `{conversation_id, tool_call_id, key}` of `key` on one peer."
  @spec ledger_records(map(), String.t()) :: [tuple()]
  def ledger_records(peer, key),
    do: :erpc.call(peer.node, :ets, :match_object, [:cluster_ledger, {:_, :_, key}], 10_000)

  @doc "How often `key` was applied on all of `peers` together."
  @spec ledger_count([map()], String.t()) :: non_neg_integer()
  def ledger_count(peers, key),
    do: peers |> Enum.map(&length(ledger_records(&1, key))) |> Enum.sum()

  @doc """
  Starts the machine of the conversation (or finds it) with the ledger tool. Run it on a peer.
  Horde keeps these options when it restarts the machine on another node, and the ledger is a
  named table that every peer has.
  """
  @spec start_machine(integer()) :: {:ok, pid()} | {:error, term()}
  def start_machine(conversation_id) do
    extension =
      SuperPi.Testing.LedgerTool.extension(%{table: :cluster_ledger, keys: :cluster_ledger_calls})

    SuperPi.Conversation.Locator.ensure_started(conversation_id, extensions: [extension])
  end

  @doc """
  Submits a turn to the machine `pid` from a new process, without waiting. Sends
  `{:turn, text, result}` to `reply_to`, where `result` is the answer of `Machine.submit/3` or
  `{:error, {kind, reason}}` when the call exits (the machine or its node went away). Run it on
  the node of the machine.
  """
  @spec submit_turn(pid(), String.t(), pid()) :: pid()
  def submit_turn(pid, text, reply_to) do
    spawn(fn ->
      result =
        try do
          SuperPi.Conversation.Machine.submit(pid, text, timeout: 120_000)
        catch
          kind, reason -> {:error, {kind, reason}}
        end

      send(reply_to, {:turn, text, result})
    end)
  end

  @doc "The newest `pi.generation` task of the conversation, as `%{status:, attempt:, owner_node:}`."
  @spec generation_task(integer()) :: map() | nil
  def generation_task(conversation_id) do
    import Ecto.Query

    SuperPi.Repo.one(
      from(t in SuperPi.Durable.Schemas.Task,
        where: t.conversation_id == ^conversation_id and t.kind == "pi.generation",
        order_by: [desc: t.id],
        limit: 1,
        select: %{
          id: t.id,
          status: t.status,
          attempt: t.attempt,
          owner_node: t.owner_node,
          lease: t.lease
        }
      )
    )
  end

  @doc """
  The stored messages of the conversation in order, as `{entry_id, role, parts}`. `parts` holds
  `{:text, text}`, `{:tool_call, name}` and `{:tool_result}` items.
  """
  @spec history(integer()) :: [{integer(), String.t(), list()}]
  def history(conversation_id) do
    import Ecto.Query

    from(e in SuperPi.Durable.Schemas.Entry,
      where: e.conversation_id == ^conversation_id and e.kind == "pi.message",
      order_by: [asc: e.id],
      select: {e.id, e.data}
    )
    |> SuperPi.Repo.all()
    |> Enum.map(fn {id, data} -> {id, data["role"], parts(data)} end)
  end

  defp parts(%{"role" => "tool"}), do: [{:tool_result}]

  defp parts(%{"content" => content}) when is_list(content) do
    Enum.flat_map(content, fn
      %{"type" => "tool_call", "name" => name} -> [{:tool_call, name}]
      %{"text" => text} -> [{:text, text}]
      _ -> []
    end)
  end

  defp parts(_), do: []

  @doc """
  Runs `SuperPi.Testing.Invariants.assert_invariants!/1` on `peer` against the shared database.
  The controller has no repo, so the check runs where the repo is. Returns `:ok` or
  `{:error, message}`.
  """
  @spec check_invariants(map()) :: :ok | {:error, String.t()}
  def check_invariants(peer),
    do: :erpc.call(peer.node, __MODULE__, :invariants_here, [], 60_000)

  @doc false
  def invariants_here do
    SuperPi.Testing.Invariants.assert_invariants!()
  rescue
    error in ExUnit.AssertionError -> {:error, error.message}
  end

  @doc """
  Runs on a peer. Starts a process that opens a transaction, takes the global sequence row
  (`Storage.next_seq!/0`, which every write takes) and keeps the transaction open until it gets
  `:release`. Sends `:seq_held` to `report_to` once it holds the row. Returns the holder pid.
  A test freezes the peer then, as a hung node would be in the middle of a write.
  """
  @spec hold_global_seq(pid()) :: pid()
  def hold_global_seq(report_to) do
    spawn(fn ->
      SuperPi.Repo.transaction(
        fn ->
          SuperPi.Durable.Storage.next_seq!()
          send(report_to, :seq_held)

          receive do
            :release -> :ok
          after
            120_000 -> :ok
          end
        end,
        SuperPi.Durable.Storage.tx_opts()
      )
    end)
  end

  @doc "The database sessions that are not idle, with their locks. Evidence for a blocked write."
  @spec pg_activity() :: [list()]
  def pg_activity do
    SuperPi.Repo.query!("""
    SELECT pid, state, wait_event_type, wait_event, now() - xact_start AS xact_age,
           left(regexp_replace(query, '\\s+', ' ', 'g'), 80)
    FROM pg_stat_activity
    WHERE datname = current_database() AND pid <> pg_backend_pid() AND state <> 'idle'
    ORDER BY xact_start
    """).rows
  end

  @doc "Whether the peer `peer` hosts `pid` in the machine supervisor (a survivor knows the machine)."
  @spec supervised_on?(map(), pid()) :: boolean()
  def supervised_on?(peer, pid) do
    children =
      :erpc.call(
        peer.node,
        Horde.DynamicSupervisor,
        :which_children,
        [SuperPi.MachineSupervisor],
        10_000
      )

    Enum.any?(children, fn {_id, child, _type, _modules} -> child == pid end)
  end

  # --- Helpers that run on a peer ---

  @doc "Spawns a process that asks a question and sends `{:answer, result}` to `reply_to`."
  def start_asker(conversation_id, reply_to) do
    spawn(fn ->
      result =
        SuperPi.UI.Broker.ask(
          conversation_id,
          %{"kind" => "questionnaire", "questions" => [%{"question" => "q"}]},
          15_000
        )

      send(reply_to, {:answer, result})
    end)
  end

  @doc "Spawns a responder: registers for the conversation and forwards each `ui_request` event to `report_to`."
  def start_responder(conversation_id, report_to) do
    spawn(fn ->
      SuperPi.Event.subscribe(conversation_id)
      SuperPi.UI.Broker.register_responder(conversation_id)
      send(report_to, {:responder_ready, node()})
      forward(report_to)
    end)
  end

  defp forward(report_to) do
    receive do
      {:conversation_event, _, %{"type" => "ui_request"} = event} ->
        send(report_to, {:ui_request, node(), event})
        forward(report_to)

      _ ->
        forward(report_to)
    end
  end

  @doc "Spawns a subscriber: forwards each event of the conversation to `report_to` as `{:probe_event, node, wire}`."
  def start_event_probe(conversation_id, report_to) do
    spawn(fn ->
      SuperPi.Event.subscribe(conversation_id)
      send(report_to, {:probe_ready, node()})
      probe_loop(report_to)
    end)
  end

  defp probe_loop(report_to) do
    receive do
      {:conversation_event, _, wire} ->
        send(report_to, {:probe_event, node(), wire})
        probe_loop(report_to)

      _ ->
        probe_loop(report_to)
    end
  end

  @doc "Starts a turn on the conversation's machine without waiting; sends `{:turn, result}` to `reply_to`."
  def submit_async(conversation_id, text, reply_to) do
    spawn(fn ->
      {:ok, pid} = SuperPi.Conversation.Locator.ensure_started(conversation_id, extensions: [])
      send(reply_to, {:turn, SuperPi.Conversation.Machine.submit(pid, text, timeout: 60_000)})
    end)
  end

  @doc "Creates a conversation with a unique tool-less agent config and returns its id."
  def create_conversation(agent \\ %{"model" => "m"}) do
    SuperPi.Durable.Storage.create_conversation!(agent: agent).id
  end

  @doc "Adds one to the conversation's input-token count inside one commit (a read-modify-write)."
  def add_usage(conversation_id) do
    SuperPi.Durable.Storage.commit(fn seq ->
      current =
        SuperPi.Durable.Doc.snapshot_for_update("conversation", conversation_id, "pi.usage") ||
          %{}

      next = %{"inputTokens" => Map.get(current, "inputTokens", 0) + 1}
      SuperPi.Durable.Doc.put_doc("conversation", conversation_id, "pi.usage", next, seq)
    end)
  end

  @doc "The status of the newest `pi.generation` task of the conversation."
  def generation_status(conversation_id) do
    import Ecto.Query

    SuperPi.Repo.one(
      from(t in SuperPi.Durable.Schemas.Task,
        where: t.conversation_id == ^conversation_id and t.kind == "pi.generation",
        order_by: [desc: t.id],
        limit: 1,
        select: t.status
      )
    )
  end

  @doc "How many `pi.generation` tasks the conversation has."
  def generation_count(conversation_id) do
    import Ecto.Query

    SuperPi.Repo.one(
      from(t in SuperPi.Durable.Schemas.Task,
        where: t.conversation_id == ^conversation_id and t.kind == "pi.generation",
        select: count(t.id)
      )
    )
  end

  @doc "Creates a task of the conversation that node `owner` runs, and returns it."
  def create_running_task(conversation_id, owner) do
    import Ecto.Query
    {:ok, task} = SuperPi.Durable.TaskEngine.create_task(conversation_id, "pi.generation", %{})
    {:ok, running} = SuperPi.Durable.TaskEngine.start_task(task.id)

    SuperPi.Repo.update_all(from(t in SuperPi.Durable.Schemas.Task, where: t.id == ^running.id),
      set: [owner_node: Atom.to_string(owner)]
    )

    running
  end

  @doc "Creates a parent conversation with a running turn task. Returns `{conversation_id, task_id}`."
  def create_parent_turn do
    conv =
      SuperPi.Durable.Storage.create_conversation!(
        agent: %{
          "model" => "m",
          "executionMode" => "accept-edits",
          "workspacePaths" => [File.cwd!()]
        }
      )

    {:ok, task} = SuperPi.Durable.TaskEngine.create_task(conv.id, "pi.generation")
    {:ok, running} = SuperPi.Durable.TaskEngine.start_task(task.id)
    {conv.id, running.id}
  end

  @doc "Calls `delegate_subagent` as a parent's turn does."
  def delegate(conversation_id, task_id, args) do
    SuperPi.Plugins.Subagent.wrap_tool("delegate_subagent", args, fn _ -> %{} end, %{
      conversation_id: conversation_id,
      active_task_id: task_id
    })
  end

  @doc "Runs the queued subagent jobs in this process (Oban is in manual mode on the peers)."
  def run_subagent_jobs, do: Oban.drain_queue(queue: :subagents)

  @doc """
  Stops the conversation's machine for good (no restart). The supervisor call has to run on the
  node that hosts the machine: `Horde.DynamicSupervisor.terminate_child/2` from another node
  returns `:ok` and leaves a remote machine running.
  """
  def stop_machine(conversation_id) do
    case SuperPi.Conversation.Locator.whereis(conversation_id) do
      pid when is_pid(pid) -> :erpc.call(node(pid), __MODULE__, :terminate_local, [pid])
      nil -> :ok
    end
  end

  @doc false
  def terminate_local(pid),
    do: Horde.DynamicSupervisor.terminate_child(SuperPi.MachineSupervisor, pid)

  @doc "The task as stored."
  def get_task(task_id), do: SuperPi.Repo.get(SuperPi.Durable.Schemas.Task, task_id)

  @doc "The messages of the conversation's active context."
  def messages(conversation_id), do: SuperPi.Durable.Context.derive(conversation_id).messages

  @doc "Reads a conversation document."
  def doc(conversation_id, kind),
    do: SuperPi.Durable.Doc.snapshot("conversation", conversation_id, kind)

  @doc "Deletes test data of the conversations."
  def cleanup(conversation_ids) do
    import Ecto.Query
    # A subagent's conversation points at its parent's task.
    SuperPi.Repo.update_all(
      from(c in SuperPi.Durable.Schemas.Conversation, where: c.id in ^conversation_ids),
      set: [owner_task_id: nil]
    )

    SuperPi.Repo.delete_all(
      from(j in Oban.Job,
        where:
          j.worker == "SuperPi.Workers.SubagentWorker" and
            fragment("(?->>'child_conversation_id')::bigint", j.args) in ^conversation_ids
      )
    )

    # A turn that slept in a backoff left a wake job (Oban is in manual mode, it never ran).
    SuperPi.Repo.delete_all(
      from(j in Oban.Job,
        where:
          j.worker == "SuperPi.Workers.GenerationWakeWorker" and
            fragment("(?->>'task_id')::bigint", j.args) in subquery(
              from(t in SuperPi.Durable.Schemas.Task,
                where: t.conversation_id in ^conversation_ids,
                select: t.id
              )
            )
      )
    )

    SuperPi.Repo.delete_all(
      from(t in SuperPi.Durable.Schemas.Task, where: t.conversation_id in ^conversation_ids)
    )

    SuperPi.Repo.delete_all(
      from(c in SuperPi.Durable.Schemas.Conversation, where: c.id in ^conversation_ids)
    )

    :ok
  end
end

defmodule SuperPi.ClusterSupport.Script do
  @moduledoc """
  The model of the peers in a fault scenario (`SuperPi.ClusterSupport.start_cluster/2`). It is the
  `:llm_responder` runtime override of every peer.

  A turn with the prompt `P` takes two model calls. The first calls the ledger tool with the key
  `P`. The second, after the tool result, answers `"done: P"`. So a completed turn has applied `P`
  once, and a turn that the cluster runs twice shows as a second ledger record.

  The first call can be held or delayed. `:script` of `start_cluster/2` is a map:

    * `:backoff_ms` - when the prompt contains `"backoff"`, the first attempt of a turn (retry
      count 0) fails with a provider backoff of this many milliseconds. The resumed attempt
      answers.

  Every first call also waits for the gate of its node (`ClusterSupport.set_gate/2`), which is open
  by default. A closed gate is how a scenario keeps a model call in flight while it injects a
  fault. The wait is bounded (90 s) so a forgotten gate cannot hang a peer for ever. The wait
  polls on purpose: it models model latency, the scenario never uses it to synchronise.
  """

  alias SuperPi.TestSupport.Faults

  @gate_timeout_ms 90_000

  @doc "The `:llm_responder` of a peer."
  @spec respond(map(), map()) :: {:ok, map()} | {:retry_after, pos_integer()}
  def respond(payload, ctx) do
    script = Application.get_env(:super_pi, :cluster_script, %{})
    prompt = last_user_text(payload)

    cond do
      Enum.any?(payload.messages, &(&1["role"] == "tool")) ->
        {:ok, Faults.text_msg("done: " <> prompt)}

      is_integer(script[:backoff_ms]) and Map.get(ctx, :llm_retries, 0) == 0 and
          String.contains?(prompt, "backoff") ->
        {:retry_after, script.backoff_ms}

      true ->
        wait_for_gate(System.monotonic_time(:millisecond) + @gate_timeout_ms)
        {:ok, Faults.tool_call_msg("call_1", "ledger_apply", %{"key" => prompt})}
    end
  end

  defp wait_for_gate(deadline) do
    open? = :ets.lookup(:cluster_gate, :open) == [{:open, true}]

    if open? or System.monotonic_time(:millisecond) >= deadline do
      :ok
    else
      receive do
      after
        20 -> wait_for_gate(deadline)
      end
    end
  end

  defp last_user_text(payload) do
    payload
    |> Map.get(:messages, [])
    |> Enum.reverse()
    |> Enum.find(&(&1["role"] == "user"))
    |> case do
      %{"content" => [%{"text" => text} | _]} -> text
      %{"content" => text} when is_binary(text) -> text
      _ -> ""
    end
  end
end

defmodule SuperPi.ClusterFaultCase do
  @moduledoc """
  Case template of the cluster fault tier (`test/super_pi/cluster/*_test.exs`, `make
  test-cluster-faults`).

  Each test starts its own peers (`start_cluster!/3`), because a fault leaves a node paused,
  killed or cut off. A test ends with `ClusterSupport.heal/0`, `SIGCONT` for every peer, the removal
  of its conversations, and the stop of the peers (all in one `on_exit`).

  Waits are real deadlines (`SuperPi.Testing.Wait.eventually/2`): the virtual clock does not reach
  the peers. The numbers are generous on purpose. Slow steps are bounded by:

  | Step | Deadline |
  |---|---|
  | a turn starts running | 30 s |
  | Horde restarts a machine, or the next request does | 60 s |
  | a node shows as down after a pause or a kill (`net_ticktime` 8 s) | 45 s |
  | a resumed turn completes | 90 s |
  | partitioned nodes reconnect after `heal/0` | 20 s |
  """

  use ExUnit.CaseTemplate

  alias SuperPi.ClusterSupport, as: Support

  # `use SuperPi.ClusterFaultCase, known_bug: true` for a module of tests of defects that are not
  # fixed yet. It leaves out the `:cluster` tag: `--only cluster` includes a test by that tag even
  # when the test is also tagged `:known_bug`, so the tier would run it and fail. The module
  # runs with `--only known_bug` or `--include known_bug` in a controller VM (see the Makefile
  # variable `CLUSTER_FAULT_ARGS`), and it is skipped without one.
  using opts do
    known_bug? = Keyword.get(opts, :known_bug, false)

    quote do
      unless unquote(known_bug?), do: @moduletag(:cluster)
      @moduletag timeout: 300_000

      if Application.compile_env(:super_pi, :storage_backend, :sqlite) != :postgres do
        @moduletag skip: "needs SUPER_PI_STORAGE_BACKEND=postgres"
      end

      if unquote(known_bug?) and not Node.alive?() do
        @moduletag skip: "needs the controller VM of `make test-cluster-faults`"
      end

      alias SuperPi.ClusterSupport, as: Support
      import SuperPi.ClusterFaultCase
    end
  end

  setup_all context do
    if context[:skip] do
      %{state: nil}
    else
      Support.ensure_distributed()
      Support.become_controller()
      # Owned by the setup_all process, so the `on_exit` of a test can read it.
      %{state: :ets.new(:cluster_fault_state, [:public, :bag])}
    end
  end

  setup %{state: state} do
    on_exit(fn ->
      peers = for {:peer, peer} <- :ets.tab2list(state), do: peer
      ids = for {:conv, id} <- :ets.tab2list(state), do: id
      :ets.delete_all_objects(state)

      Support.heal_quietly()
      for peer <- peers, do: Support.resume_quietly(peer)

      survivor = Enum.find(peers, &Support.os_alive?/1)
      if survivor && ids != [], do: :erpc.call(survivor.node, Support, :cleanup, [ids], 60_000)
      Support.stop_peers(peers)
    end)

    :ok
  end

  @doc "Starts the peers of a scenario (see `ClusterSupport.start_cluster/2`) and registers them for cleanup."
  def start_cluster!(%{state: state}, count, opts \\ []) do
    peers = Support.start_cluster(count, opts)
    for peer <- peers, do: :ets.insert(state, {:peer, peer})
    peers
  end

  @doc "Creates a conversation through `peer` and registers it for cleanup."
  def conversation!(%{state: state}, peer) do
    id = :erpc.call(peer.node, Support, :create_conversation, [], 60_000)
    :ets.insert(state, {:conv, id})
    id
  end

  @doc "Polls `fun` until it is truthy. Fails after `timeout` ms and names `what`."
  def wait_until(fun, timeout, what),
    do: SuperPi.Testing.Wait.eventually(fun, timeout: timeout, interval: 100, message: what)

  @doc "Calls `Support.fun(args)` on `peer`."
  def on(peer, fun, args \\ []), do: :erpc.call(peer.node, Support, fun, args, 60_000)

  @doc """
  Starts a turn on the conversation's machine and returns when the turn is running and a
  survivor knows the machine, so a fault that follows cannot lose the machine unreplicated.

  The gates of all peers are closed first, so the first model call stays in flight until the
  scenario opens a gate. Returns `%{id:, pid:, owner:, others:, key:}`. The prompt (and the
  ledger key) is `key`. Options: `:status` (the task status to wait for, default `"running"`,
  `"sleeping"` for a backoff turn) and `:gate` (`:closed`, the default, or `:open`).
  """
  def begin_turn!(ctx, peers, key, opts \\ []) do
    status = Keyword.get(opts, :status, "running")
    for peer <- peers, do: Support.set_gate(peer, Keyword.get(opts, :gate, :closed) == :open)
    id = conversation!(ctx, hd(peers))
    {:ok, pid} = on(hd(peers), :start_machine, [id])
    owner = Enum.find(peers, &(&1.node == node(pid)))
    others = peers -- [owner]

    :erpc.call(owner.node, Support, :submit_turn, [pid, key, self()])

    wait_until(
      fn -> match?(%{status: ^status}, on(hd(others), :generation_task, [id])) end,
      30_000,
      "the turn #{key} to be #{status}"
    )

    # The task is `running` before the machine has finished its reads and writes. A fault that
    # lands then can freeze the node inside a database transaction (see `hung_writer_test.exs`).
    # Wait for the state in which the machine only waits: the model call (held by the gate) or
    # the backoff timer.
    waiting_state = if status == "sleeping", do: :sleeping_backoff, else: :streaming_llm

    wait_until(
      fn -> match?({^waiting_state, _}, SuperPi.Conversation.Machine.get_state(pid)) end,
      30_000,
      "the machine to wait in #{waiting_state}"
    )

    wait_until(
      fn -> Support.supervised_on?(hd(others), pid) end,
      30_000,
      "a survivor to learn the machine"
    )

    %{id: id, pid: pid, owner: owner, others: others, key: key}
  end

  @doc """
  Waits for a machine of the conversation on a node other than `dead`. Horde usually restarts
  the machine of a lost node. When it does not (see `cluster_test.exs`), the next request does,
  so this makes that request. Returns the new machine pid. Unless `resumed: false`, it also waits
  until the new machine has taken the running task over (`attempt` 1 or more).
  """
  def takeover!(%{id: id}, survivors, dead_node, opts \\ []) do
    asker = hd(survivors)

    restarted? =
      try do
        wait_until(
          fn ->
            match?(
              new when is_pid(new) and node(new) != dead_node,
              :erpc.call(asker.node, SuperPi.Conversation.Locator, :whereis, [id], 10_000)
            )
          end,
          30_000,
          "Horde to restart the machine"
        )

        true
      rescue
        ExUnit.AssertionError -> false
      end

    {:ok, pid} =
      if restarted?,
        do: {:ok, :erpc.call(asker.node, SuperPi.Conversation.Locator, :whereis, [id])},
        else: on(asker, :start_machine, [id])

    if Keyword.get(opts, :resumed, true), do: assert_taken_over!(id, asker, pid)
    pid
  end

  defp assert_taken_over!(id, asker, pid) do
    wait_until(
      fn ->
        match?(
          %{status: "running", attempt: attempt} when attempt >= 1,
          on(asker, :generation_task, [id])
        )
      end,
      60_000,
      "the new machine on #{node(pid)} to resume the turn"
    )
  rescue
    error in ExUnit.AssertionError ->
      # A frozen node can hold a database lock. Show the sessions that are not idle.
      activity = on(asker, :pg_activity)

      reraise %{error | message: error.message <> "\nactive sessions: #{inspect(activity)}"},
              __STACKTRACE__
  end

  @doc """
  The turn ran once: the task is completed, the history holds one user message, one tool call, one
  tool result and one answer, the ledger applied the key once on `peers`, and the durable
  invariants hold. `peers` are the nodes that are alive. With `ledger: false` the ledger check is
  left out, for a scenario in which the node that ran the tool has ended and took its ledger.
  """
  def assert_ran_once!(%{id: id, key: key}, peers, opts \\ []) do
    import ExUnit.Assertions

    done = hd(peers)

    assert %{status: "completed"} = on(done, :generation_task, [id])
    assert on(done, :generation_count, [id]) == 1

    messages = on(done, :history, [id])
    parts = Enum.flat_map(messages, fn {_id, role, parts} -> Enum.map(parts, &{role, &1}) end)

    assert Enum.count(parts, &(&1 == {"user", {:text, key}})) == 1, inspect(messages)

    assert Enum.count(parts, &(&1 == {"assistant", {:tool_call, "ledger_apply"}})) == 1,
           inspect(messages)

    assert Enum.count(parts, &match?({"tool", {:tool_result}}, &1)) == 1, inspect(messages)

    assert Enum.count(parts, &(&1 == {"assistant", {:text, "done: " <> key}})) == 1,
           inspect(messages)

    if Keyword.get(opts, :ledger, true), do: assert(Support.ledger_count(peers, key) == 1)
    assert_invariants!(done)
  end

  @doc "Runs the durable invariants (T20) against the shared database from `peer`."
  def assert_invariants!(peer) do
    case Support.check_invariants(peer) do
      :ok -> :ok
      {:error, message} -> ExUnit.Assertions.flunk(message)
    end
  end
end
