# scratch-workspace-swept-after-owner-loss

## Evidence trail
- REQ-WS-03. `Env.Workspace.cleanup_scratch/2` on `:idle` enter; `Workspace.sweep/0` at recovery; `scratch_ttl_hours` default 24.

## Failure scenario
Kill during a turn with a `scratch` workspace. The node restarts and the directory remains until the TTL sweep.

## Check
Shorten the TTL. `eventually_`: no scratch dir for a terminal task. Sweep runs only at machine recovery, so a node with no recovered machines may never sweep (check).

## Open questions
- Can `scratch_ttl_hours` be shortened below one hour? `env/workspace.ex` computes `scratch_ttl_hours * 3600`; a fractional value gives a float. Not checked.
