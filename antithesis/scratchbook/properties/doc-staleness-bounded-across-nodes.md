# doc-staleness-bounded-across-nodes

Split from `doc-reads-monotonic-across-nodes` on 2026-11-04.

## Evidence trail
- REQ-CLU-05. `durable/doc_cache.ex`: after commit, `Phoenix.PubSub.broadcast_from` the written keys; other nodes drop them. Backed by `doc_cache_ttl_ms` (default 5 s when nodes are connected, infinite on one node). "This is best effort ... a node can still read an old value for a moment."
- `Doc.put_ets_overlay` entries are `:pinned` and never expire.
- `Storage.configure_agent!` and `record_usage!` read with `snapshot_for_update` inside the transaction, so writers do not lose updates (cluster test "concurrent usage updates from two nodes add up").
- Reads (`Doc.snapshot`) use the cache.


## Failure scenario
PubSub partition: node B keeps a cached `pi.agent` with an old `executionMode` for up to TTL. A turn on B decides a tool call with the old mode. Also: a "single node" detection (`Node.list() == []`) turns the TTL off when the node is isolated, so a partitioned node serves a cached value forever.

## Check
After quiet, `Always`: all nodes return the database seq. `Sometimes`: a node answered with an older seq than the database (proves the stale window is reachable).

## Instrumentation
Existing: none. Missing: none needed.

## Open questions
- Is stale `pi.agent` allowed to authorize a tool after the mode was lowered on another node? Links to `permission-gate-never-bypassed`.
- `ttl/0` returns `:infinity` when `Node.list() == []`. Acceptable? `(needs human input)`

### Investigation Log

#### Is an infinite cache TTL on an isolated node acceptable?

- 2026-10-30 (first pass) and 2026-11-04. Examined: `durable/doc.ex` `ttl/0`; `durable/doc_cache.ex` invalidation.
- Found: `:auto -> if Node.list() == [], do: :infinity, else: 5_000`. Invalidation is sent only when `Node.list() != []`. A node that a partition isolates keeps every cached document until the partition heals and a later commit invalidates it.
- Not found: a requirement that covers an isolated node. REQ-CLU-05 assumes connected nodes.
- Conclusion: `(needs human input)`. If not acceptable, the TTL must not depend on `Node.list()`.
