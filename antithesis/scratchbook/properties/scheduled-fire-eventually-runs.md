# scheduled-fire-eventually-runs

Split from `scheduled-fire-exactly-once` on 2026-11-04.

## Evidence trail
- `schedule.ex`: a tick fires a due schedule when it is at most two minutes late (`@grace_minutes`), or always with `catch_up: true` (`fire? = s.catch_up or lag <= @grace_minutes`).
- Runs are created with `restart_limit: 2` and `abandon_on_restart: not s.catch_up`. A `catch_up: false` run is cancelled at its first machine restart.
- Doc 27 verification: the run "survives the owner node being killed".

## Why the old check was wrong
The earlier liveness check required a run for every minute up to now. With `catch_up: false`, a fire that no node ticked within the grace window is skipped by design, so a long outage or a clock jump forward would report a false failure.

## Check
`eventually_`: for `catch_up: true` schedules, every `fire_at` up to now minus a margin has exactly one run task. For `catch_up: false` schedules, every `fire_at` that a tick saw within the grace window has one. A run that `abandon_on_restart` cancelled counts as a run. `Sometimes`: a clock jump crossed a fire minute.

## Open questions
- Clock faults availability. `(needs human input)`
- Which data defines "ticked within the grace window" for the workload: `oban_jobs` rows or `last_fire_at`?

### Investigation Log

#### Are clock faults available?

- 2026-11-04. Examined: `deployment-topology.md` fault table; the repo has no tenant configuration.
- Found: the property needs clock jitter for the clock-jump `Sometimes`. Without it, the property still runs with kill and partition faults.
- Not found: the tenant's fault settings. They are not in the repository.
- Conclusion: `(needs human input)`. The tenant owner confirms.
