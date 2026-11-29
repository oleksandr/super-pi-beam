# agent-doc-tools-no-lost-update

Added 2026-11-04 by the catalog review. The code is new since the first research pass (commit `f81cbde`, refined in `2c09e92`).

## Evidence trail
- `mcp/manager.ex` `declare_tools/1`: inside `:global.trans({{:mcp_declare, conversation_id}, self()}, ...)` it reads `Doc.snapshot("conversation", id, "pi.agent")`, computes `tools ++ new_tools`, and calls `Storage.configure_agent!(id, %{"tools" => ...})`.
- `durable/doc.ex` `snapshot/4` reads the ETS cache first.
- `durable/storage.ex` `configure_agent!/2` locks the row with `snapshot_for_update` and merges `changes` key by key. The `"tools"` key is replaced whole, so the merge keeps the stale list from the caller.
- Callers: the machine at start (`conversation/machine.ex`) and an ACP session. The comment says "A lock keeps one update from losing the other", which covers two `declare_tools` calls only.

## Failure scenarios
- `session.configure` sets `tools` while `declare_tools` holds a stale snapshot: the configured change is lost.
- Partition: `:global` locks are per partition, so two nodes run `declare_tools` for one conversation at the same time. Each overwrites `tools` from its own snapshot.
- A stale cache entry (TTL 5 s, or `:infinity` on an isolated node) feeds an old list into the write.

## Check
`eventually_`: the committed `pi.agent` `tools` list contains every MCP tool registered for the conversation and every tool set by `session.configure`. `Sometimes`: two tool-list writes on one conversation overlapped in time (from `document_revisions` timestamps).

## Instrumentation
Existing: none. Optional SUT hook in `declare_tools/1`: `Always(snapshot seq == committed seq)` before the write.

## Open questions
- How does the workload trigger `declare_tools/1` on demand?
- Is a `session.configure` that sets `tools` meant to replace the list?
