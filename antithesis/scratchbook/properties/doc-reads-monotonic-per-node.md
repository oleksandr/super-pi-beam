# doc-reads-monotonic-per-node

Split from `doc-reads-monotonic-across-nodes` on 2026-11-04. The per-node safety half lives here; the cross-node liveness half is `doc-staleness-bounded-across-nodes`.

## Evidence trail
- REQ-CLU-05. `durable/doc_cache.ex`: after commit, `Phoenix.PubSub.broadcast_from` the written keys; other nodes drop them. Backed by `doc_cache_ttl_ms` (default 5 s when nodes are connected, infinite on one node). "This is best effort ... a node can still read an old value for a moment."
- `Doc.put_ets_overlay` entries are `:pinned` and never expire.
- `Storage.configure_agent!` and `record_usage!` read with `snapshot_for_update` inside the transaction, so writers do not lose updates (cluster test "concurrent usage updates from two nodes add up").
- Reads (`Doc.snapshot`) use the cache.


## Failure scenario
A node serves `pi.agent` at `seq` 20 from a pinned overlay, then the overlay is dropped and a cache refill or a stale PubSub-era entry returns `seq` 18. A session on that node sees its permission mode or tool list move backward.

## Check
Per node poll `session.get_state` (doc seq in the reply). `Always` in `anytime_`: seq per node and document never decreases.

## Instrumentation
Existing: none. Missing: none needed.

## Open questions
- None
