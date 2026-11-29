# client-disconnect-keeps-turn-durable

## Evidence trail
- Doc 24 (older commit): non-stream gateway path "can time out and return 500 while the turn continues". `Machine.submit/3` is a blocking `gen_statem.call` with a 30 s default.
- The gateway request process calls `submit`; the machine is a separate process under Horde.

## Failure scenario
Client connection drops mid-stream. Gateway process exits. Machine replies to a dead `from`. Check that the machine ignores it and finishes. Also check that a client retry after 500 is covered by `submit-idempotent-by-request-id`.

## Check
Workload aborts HTTP requests at random points (network fault or client close). `eventually_`: every turn that started is terminal and has a stored assistant entry (or a failed task with a reason).

## Instrumentation
Existing: none.

## Open questions
- Which process owns the SSE subscription? A subscriber crash must not affect the machine.
