defmodule SuperPi.Clock do
  @moduledoc """
  The single source of time for library code.

  Library code must not read the system clock or arm timers directly. It calls this module, which
  dispatches to the module in `config :super_pi, :clock` (default `SuperPi.Clock.System`).
  `test/super_pi/clock_audit_test.exs` fails on any direct read in `lib/` outside this file.

  | Function | Replaces | Use for |
  |---|---|---|
  | `utc_now/0` | the UTC wall clock as a `DateTime` | stored timestamps, expiry dates |
  | `system_ms/0` | the Unix time in milliseconds | wire timestamps, token expiry |
  | `monotonic_ms/0` | the monotonic clock in milliseconds | deadlines, TTLs, elapsed time |
  | `monotonic_native/0` | the monotonic clock in native units | telemetry durations |
  | `send_after/3` | a one-shot timer message | timeouts and periodic ticks |

  Tests set `config :super_pi, :clock, SuperPi.Testing.Clock`. That module is a virtual clock
  scoped to one test, and it uses the real clock for every process that has no virtual clock.

  `receive ... after` and `:gen_statem` `state_timeout` actions are not timers of this module.
  They keep the real clock. Compute their durations from this module where a deadline matters.

  Oban `scheduled_at` is out of scope. Oban compares it with the database time.
  """

  @doc "The current UTC time."
  @callback utc_now() :: DateTime.t()

  @doc "The current Unix time in milliseconds."
  @callback system_ms() :: integer()

  @doc "The monotonic time in milliseconds. Only differences are meaningful."
  @callback monotonic_ms() :: integer()

  @doc "The monotonic time in native units, for `:telemetry` durations."
  @callback monotonic_native() :: integer()

  @doc "Sends `message` to `dest` after `delay_ms` milliseconds. Returns the timer reference."
  @callback send_after(dest :: pid() | atom(), message :: term(), delay_ms :: non_neg_integer()) ::
              reference()

  @doc "The current UTC time."
  @spec utc_now() :: DateTime.t()
  def utc_now, do: impl().utc_now()

  @doc "The current Unix time in milliseconds."
  @spec system_ms() :: integer()
  def system_ms, do: impl().system_ms()

  @doc "The current Unix time in whole seconds."
  @spec system_seconds() :: integer()
  def system_seconds, do: Integer.floor_div(system_ms(), 1_000)

  @doc "The monotonic time in milliseconds. Only differences are meaningful."
  @spec monotonic_ms() :: integer()
  def monotonic_ms, do: impl().monotonic_ms()

  @doc "The monotonic time in native units, for `:telemetry` durations."
  @spec monotonic_native() :: integer()
  def monotonic_native, do: impl().monotonic_native()

  @doc "Sends `message` to `dest` after `delay_ms` milliseconds. Returns the timer reference."
  @spec send_after(pid() | atom(), term(), non_neg_integer()) :: reference()
  def send_after(dest, message, delay_ms), do: impl().send_after(dest, message, delay_ms)

  # Read at run time, so the dispatch adds no compile-time dependency on the clock modules.
  defp impl, do: Application.get_env(:super_pi, :clock, SuperPi.Clock.System)
end

defmodule SuperPi.Clock.System do
  @moduledoc "The real clock. The default for `SuperPi.Clock`."

  @behaviour SuperPi.Clock

  @impl true
  def utc_now, do: DateTime.utc_now()

  @impl true
  def system_ms, do: Elixir.System.system_time(:millisecond)

  @impl true
  def monotonic_ms, do: Elixir.System.monotonic_time(:millisecond)

  @impl true
  def monotonic_native, do: Elixir.System.monotonic_time()

  @impl true
  def send_after(dest, message, delay_ms), do: Process.send_after(dest, message, delay_ms)
end
