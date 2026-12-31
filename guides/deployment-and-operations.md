# Deployment, Clustering & Operations

### Observability: Traces, Metrics, Logs

**Traces (OpenTelemetry).** Every conversation turn is a span tree: `super_pi.gateway.request` (when the turn came over HTTP) > `super_pi.turn` > `chat <model>` (one per provider call, with `gen_ai.usage.input_tokens` and `output_tokens`) and `execute_tool <name>`. Failures set the span status to `error`. Prompts, answers and tool arguments are never recorded. Spans are no-ops until you point the app at a collector:

```bash
# for example Jaeger: docker run -p 16686:16686 -p 4318:4318 jaegertracing/all-in-one
OTEL_EXPORTER_OTLP_ENDPOINT=http://localhost:4318 OTEL_SERVICE_NAME=super-pi-beam bin/super-pi gateway 4000
# then open http://localhost:16686 and pick the service
```

The exporter is OTLP over HTTP. Other `OTEL_*` variables are read by the OpenTelemetry SDK. A streamed gateway response ends its request span when the headers are sent, so the turn span can outlive it.

**Metrics (Prometheus).** `GET /metrics` on the gateway (same authentication as the API) exposes `super_pi_turn_total`, `super_pi_llm_requests_total`, `super_pi_llm_input_tokens`, `super_pi_llm_output_tokens`, `super_pi_tool_calls_total`, and duration histograms (`*_duration_milliseconds_bucket`), labelled by model, tool and status. The same data is emitted as `:telemetry` events (`[:super_pi, :turn | :llm | :tool, :stop]`), so any `Telemetry.Metrics` reporter can consume it (`SuperPi.Telemetry.metrics/0`).

**Logs.** Log lines from a conversation carry `conversation_id` and `task_id`. In `rpc --stdio` and `mcp` modes logs go to stderr.


### Production PostgreSQL

"PostgreSQL" here means a separate instance reached over the network: your own server or a managed service (RDS, Cloud SQL, Azure Database, Neon). SQLite stays the default for a single local node.

```bash
export SUPER_PI_STORAGE_BACKEND=postgres
export DATABASE_URL=ecto://app:secret@db.example.com:5432/super_pi
export SUPER_PI_DB_SSL=verify-full           # disable (default) | require | verify-full
export SUPER_PI_DB_SSL_CA=/etc/ssl/rds-ca.pem  # optional; default is the system CA store
export POOL_SIZE=10                          # connections per node
```

| Variable | Meaning |
|---|---|
| `SUPER_PI_DB_SSL` | `require` encrypts but does not check the certificate. `verify-full` checks the chain and the host name. `sslmode=` in `DATABASE_URL` is read when this is unset. |
| `SUPER_PI_DB_SSL_CA`, `SUPER_PI_DB_SSL_SNI` | CA bundle, and the name to verify (default: the host of the URL). |
| `SUPER_PI_DB_SSL_CERT`, `SUPER_PI_DB_SSL_KEY` | Client certificate, for servers that require one. |
| `POOL_SIZE`, `SUPER_PI_DB_QUEUE_TARGET`, `SUPER_PI_DB_QUEUE_INTERVAL` | Pool size per node, and the checkout wait (ms) before the pool sheds load. Total connections are about nodes x pool size, plus Oban's listener. |
| `SUPER_PI_DB_IPV6` | `true` to connect over IPv6. |
| `SUPER_PI_SQLITE_PATH` | SQLite file. A release defaults to the per-user data directory. |

**Migrations.** The development default applies pending migrations at start. A production release does not (`auto_migrate: false`), so a rolling deploy cannot race on the schema. Run the migration as a separate step before the new version takes traffic:

```bash
bin/super_pi eval "SuperPi.Release.migrate()"
bin/super_pi eval "SuperPi.Release.rollback(20261030000001)"   # back to a version
```

`SUPER_PI_AUTO_MIGRATE=true` migrates at boot instead.

**Poolers.** Connect directly, or through a pooler in *session* mode. Transaction-mode pooling (pgbouncer `pool_mode=transaction`) is not supported: Oban waits for jobs with `LISTEN/NOTIFY`, which needs one session, and the driver prepares statements per connection.

**Gateway sessions** (`x-session-id` to conversation) are stored in the `gateway_sessions` table, so they survive a restart and are shared by every node. Idle sessions expire after `gateway_session_ttl_days` (90), and the table keeps at most `gateway_session_limit` rows (100,000).

TLS is tested against a real server: `make test-postgres-tls` creates the certificates, starts PostgreSQL with TLS in Docker and runs `test/super_pi/postgres_tls_test.exs`. To use your own server, see the file for the variables.

### Multi-Node Cluster

A cluster is several BEAM nodes, joined with `libcluster`, that share one PostgreSQL. SQLite is single-node: the application refuses to start with a cluster strategy and `SUPER_PI_STORAGE_BACKEND` other than `postgres`.

| Variable | Meaning |
|---|---|
| `SUPER_PI_CLUSTER_STRATEGY` | `none` (default), `epmd`, `dnspoll`, `kubernetes_dns` or `gossip`. |
| `SUPER_PI_CLUSTER_HOSTS` | `epmd`: comma-separated node names, for example `super_pi@10.0.0.1,super_pi@10.0.0.2`. |
| `SUPER_PI_CLUSTER_DNS_QUERY`, `SUPER_PI_CLUSTER_NODE_BASENAME` | `dnspoll`: the DNS name that lists all nodes, and the node name prefix (default `super_pi`). |
| `SUPER_PI_CLUSTER_K8S_SERVICE` | `kubernetes_dns`: the headless Service name. |
| `SUPER_PI_CLUSTER_GOSSIP_SECRET`, `SUPER_PI_CLUSTER_GOSSIP_PORT` | `gossip`: shared secret and UDP port (default 45892). |
| `SUPER_PI_CLUSTER_POLL_MS` | Polling interval for `dnspoll` and `kubernetes_dns` (default 5000). |
| `RELEASE_NODE`, `RELEASE_COOKIE` | Node name and cookie of a release. Every node needs the same cookie. |

Task lease (all backends, set in `config :super_pi`):

| Key | Meaning |
|---|---|
| `:task_lease_ms` | Length of a task lease in milliseconds (default `30_000`). The owner heartbeats every third of it. A longer lease delays the takeover from a hung but visible owner. A shorter one risks a takeover while a machine is blocked in a slow hook (the machine heartbeats from its own process). |

Event stream (all backends, set in `config :super_pi`):

| Key | Meaning |
|---|---|
| `:event_consumer_window` | Events that a subscriber can hold unread in its mailbox (default `100`). |
| `:event_buffer_max` | Events in the buffer of one subscriber (default `1000`). |
| `:event_replay_size` | Events that the node of a machine keeps per conversation for `after_seq` (default `256`). |
| `:event_replay_ttl_ms` | A conversation that publishes nothing for this long loses its replay ring (default `600_000`). |

Durable invariant check (all backends, set in `config :super_pi` or by environment variable):

| Key | Meaning |
|---|---|
| `:invariant_check` (`SUPER_PI_INVARIANT_CHECK=true`) | Off by default. When on, an Oban cron entry runs `SuperPi.Workers.InvariantWorker` every 10 minutes (one job for the whole cluster, queue `invariants`). The job runs `SuperPi.Durable.Invariants.check/1`. It repairs nothing. |

The check finds a tool call without exactly one result, a finished task that still holds a lease, a repeated or impossible `seq`, an entry, task or submission without a conversation, broken task or fork links, and an accepted submission without a task. Each violation emits the telemetry event `[:super_pi, :invariants, :violation]` with the metadata `:kind`, `:conversation_id`, `:task_id` and `:message`, and a run with violations writes one log warning. The kinds and the cost are in the moduledoc of `SuperPi.Durable.Invariants`. In tests, tag a test or module with `:invariants` (`SuperPi.DataCase`, `SuperPi.Testing.HarnessCase`) to run `SuperPi.Testing.Invariants.assert_invariants!/0` when it ends, or call it in the test.

What the cluster guarantees:

- **One machine per conversation.** The machine is registered in `Horde.Registry`, so a request on any node reaches it. `GET /cluster` and `SuperPi.Cluster.status/0` show members and machines per node.
- **Failover.** When the node of a machine stops, `Horde.DynamicSupervisor` starts the machine on another node. It starts in `:recovering`, finds the task that was running and resumes it. A running task has a lease: a random token and an expiry on database time. The machine that owns the task extends the lease every third of its length, so a second node does not reset a turn that is still running. A node that is not visible, or whose lease ran out (a hung owner that is still visible), loses its task at the next recovery. Recovery clears the token. The old machine then fails its next task write or entry append, emits `[:super_pi, :task, :fenced]` and exits with reason `:fenced`. The history keeps no entry of the old machine after the takeover.
- **Coherent documents.** After a commit, every node discards cached copies with an older seq.
- **Questions across nodes.** A client on any node can answer a question that a machine on another node asks.
- **Drain.** On SIGTERM a node stops taking turns and finishes the running ones (see *Rolling deploys* in `deploy/README.md`).

Known limits:

- MCP HTTP sessions (`POST /mcp`) are kept in an ETS table of the node that answered `initialize`. A request with that `Mcp-Session-Id` on another node gets `404`, and a conforming client starts a new session. Sticky routing only saves that round trip. Sharing MCP sessions across nodes is not done.
- Horde is eventually consistent. During a netsplit two machines can briefly exist for one conversation. The task lease prevents both from running one task.
- Horde sometimes does not restart a machine after a hard node kill. It was seen when the first node of the Horde cluster died: the survivors dropped the machine and started nothing. The next request for the conversation starts it, and recovery resumes the turn. Until then the turn waits.
- A resumed turn can repeat a tool call that ran before the node died.
- `scratch` and `local` workspaces do not survive the loss of a node. Use a `shared` workspace or artifacts (see *Workspaces and Artifacts*).

The multi-node tests start three Erlang nodes against a test PostgreSQL (`make test-cluster`; see the `Makefile` for the variables).

### Deployment

Super-Pi builds as an Elixir release (`mix release super_pi`) and as a Docker image (`docker build -t super-pi .`). Examples for the three common targets are in [`deploy/`](deploy/README.md):

- **Docker / compose:** `deploy/docker-compose.yml` starts PostgreSQL, a one-shot migration and two clustered nodes (`docker compose up`).
- **VMs and Proxmox:** `deploy/vm/` has a systemd unit and an environment file (static `epmd` host list, or `dnspoll`).
- **Kubernetes:** `deploy/kubernetes/super-pi.yaml` has a Deployment, a headless Service for discovery (`kubernetes_dns`), a migration Job, readiness on `/ready` and a PodDisruptionBudget.

A release does not migrate at boot. Run `bin/super_pi eval "SuperPi.Release.migrate()"` first. The gateway starts from `SUPER_PI_GATEWAY=true` (with `SUPER_PI_GATEWAY_BIND`, `SUPER_PI_GATEWAY_PORT`, `SUPER_PI_GATEWAY_TOKEN`). `GET /ready`, `GET /health` and `GET /cluster` support probes and operations.


---

## Running the Property-Based Test Suite

Super-Pi-BEAM uses **`ExUnitProperties` (`StreamData`)** property-based testing across the core subsystems, plus unit and integration tests.

```bash
mix test                                   # whole suite on SQLite
mix test test/super_pi/properties          # property tests only
mix test --seed 0                          # fixed seed; a failure prints the shrunk input
```

**PostgreSQL.** The same suite runs on PostgreSQL. Two more kinds of test need a real server and are excluded by default:

```bash
export SUPER_PI_STORAGE_BACKEND=postgres
export DATABASE_URL=ecto://user:pass@localhost/super_pi_test   # the database must exist
mix test                                   # whole suite on PostgreSQL

# Real-concurrency tests and the migration property (tag :postgres).
# The migration property migrates down, so give it its own scratch database.
export SUPER_PI_MIGRATION_TEST_URL=ecto://user:pass@localhost/super_pi_migration
mix test --only postgres
```

**Live providers.** Smoke tests against real provider APIs (cost money, need network) run only when asked and skip without a key:

```bash
GEMINI_API_KEY=... mix test --include live test/super_pi/ai/live_provider_test.exs
```

**Make targets.** The project has no CI service. Run these before a merge:

| Target | Runs |
| --- | --- |
| `make test` | SQLite suite. Compiler warnings fail the run. |
| `make test-postgres` | The suite and the `:postgres` tests against PostgreSQL 18 in Docker. |
| `make test-cluster` | Multi-node tests. Needs `DATABASE_URL`; `make pg-up` starts a PostgreSQL for it. |
| `make test-postgres-tls` | TLS tests against PostgreSQL in Docker. |
| `make test-image` | Builds the Docker image, starts it and probes `/health`. |

To run the PostgreSQL suite against your own server, use the commands in *PostgreSQL* above.

---

