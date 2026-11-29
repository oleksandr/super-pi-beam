# Opt-in tiers. Every tag is excluded by default, whether or not its service is present, so a
# default run never changes with the machine. Each tier has a Makefile target; the suite prints
# the skipped ones at the end.
#
# - :postgres needs a database: `make test-postgres`.
# - :cluster starts three Erlang nodes against PostgreSQL: `make test-cluster`.
# - :live calls real provider APIs: `GEMINI_API_KEY=... mix test --only live`.
# - :faults injects faults: `make test-faults`.
# - :sweep runs long sweeps: `make test-sweep`.
# - :known_bug marks a test for a defect that is not fixed yet; it fails on purpose:
#   `make test-known-bugs`.
# - :slow marks tests that take more than a few seconds: `mix test --only slow`.
tiers = [
  postgres: "make test-postgres",
  cluster: "make test-cluster",
  live: "mix test --only live",
  faults: "make test-faults",
  sweep: "make test-sweep",
  known_bug: "make test-known-bugs",
  slow: "mix test --only slow"
]

# Expected error and warning logs of a test are kept out of the console and shown only when
# that test fails.
ExUnit.start(exclude: Keyword.keys(tiers), capture_log: true)

SuperPi.TestSupport.LogFilter.install()

ExUnit.after_suite(fn _results ->
  config = ExUnit.configuration()
  included = List.wrap(config[:include])
  excluded = List.wrap(config[:exclude])

  for {tag, command} <- tiers, tag in excluded, tag not in included do
    IO.puts("Skipped tier :#{tag}. Run it with: #{command}")
  end
end)

Ecto.Adapters.SQL.Sandbox.mode(SuperPi.Repo.active_repo(), :manual)
