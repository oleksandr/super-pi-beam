import Config

config :logger, level: :info

# Compile the test kit (`lib/super_pi/testing`) in dev too, so Dialyzer checks it.
config :super_pi, :testing, true
