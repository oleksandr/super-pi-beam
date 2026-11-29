defmodule SuperPi.CommandRunner do
  @moduledoc """
  Seam for running external OS commands from plugins (`git`, `sh`, hook scripts).

  Plugins call `run/2`. The implementation is the module in
  `config :super_pi, :command_runner` (default `SuperPi.CommandRunner.Default`). Tests replace it
  with `SuperPi.Testing.CommandRunner`, or set `:command_runner` in `SuperPi.RuntimeOverrides`.

  Options:
  - `:cd` - working directory.
  - `:env` - list of `{name, value}` string pairs added to the environment.
  - `:timeout` - milliseconds. On expiry the process tree is killed and the result is
    `{:error, :timeout}`. Default `:infinity`.
  - `:stderr` - `:merge` (default) puts stderr into `out`. `:inherit` leaves it on the VM's stderr.

  `SuperPi.Env.SandboxRunner` (tools) has its own seam and does not use this module.
  """

  @type opts :: [
          cd: Path.t(),
          env: [{String.t(), String.t()}],
          timeout: timeout(),
          stderr: :merge | :inherit
        ]

  @type result :: {:ok, %{exit: integer(), out: binary()}} | {:error, term()}

  @doc "Runs `argv` (executable name or path first) and collects its output."
  @callback run(argv :: [String.t()], opts()) :: result()

  @doc "Runs `argv` with the configured implementation."
  @spec run([String.t()], opts()) :: result()
  def run([_ | _] = argv, opts \\ []), do: impl().run(argv, opts)

  @doc "The configured implementation module."
  @spec impl() :: module()
  def impl do
    SuperPi.RuntimeOverrides.command_runner() ||
      Application.get_env(:super_pi, :command_runner, SuperPi.CommandRunner.Default)
  end
end
