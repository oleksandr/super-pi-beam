# shared-file-lock-excludes-concurrent-edits

## Evidence trail
- `env/shared.ex`: `pg_advisory_xact_lock(hash(path))` inside `Repo.transaction` with 120 s timeout, around the file write. SQLite path takes no advisory lock.
- `env/file_lock.ex`: per-node `GenServer` lock keyed by `{env_id, canonical_path}`; `with_lock` timeout returns `{:error, :lock_timeout}`.
- REQ-WS-05, REQ-SAFE-05.

## Failure scenario
A database partition during the transaction: the connection drops, PostgreSQL releases the advisory lock, the file write on the node may still run. A second node takes the lock and edits the same file. Also a long edit holds a pool connection for the whole edit.

## Check
Tagged append edits from three nodes on one file. `Always`: every tag present.

## Cost
Needs a volume shared by the three SUT containers.

## Open questions
- Can one volume be mounted on three containers in the Antithesis environment? `(partial: Docker Compose volumes are supported; a volume shared by several containers is not described)`

### Investigation Log

#### Does the Antithesis environment support a volume shared by three containers?

- 2026-11-04. Examined: Antithesis docs `/docs/setup/docker_compose/` (via `snouty docs`); `env/shared.ex` `locked/2`.
- Found: the compose guide shows per-service `volumes` mounts. The lock is `pg_advisory_xact_lock` inside a transaction with a 120 s timeout, released when the transaction ends.
- Not found: a statement on one named volume mounted by several services, or on how faults treat a shared mount.
- Conclusion: `(partial)`. Ask Antithesis support, or try it in the first `snouty validate`.
