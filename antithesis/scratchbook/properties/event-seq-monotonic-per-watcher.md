# event-seq-monotonic-per-watcher

## Evidence trail
- REQ-PBT-07 (doc 11) tests K = 2 ack-clocked backpressure in process. Doc 27 verification: "An AG-UI client ... disconnects mid-turn, reconnects and ends with consistent state from the fresh snapshot."
- `rpc/server.ex` watch state, `gateway/agui.ex`.

## Check
RPC client over TCP with `session.watch`. `Always`: event `seq` strictly increasing between snapshots; after reconnect the snapshot `seq` is at least the last seen.

## Why P2
Mostly in-process logic. A unit-level stateful property covers most of it. Antithesis adds network cuts only.

## Open questions
- None.
