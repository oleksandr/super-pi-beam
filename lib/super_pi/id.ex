defmodule SuperPi.Id do
  @moduledoc """
  The one source of generated identifiers in library code.

  Callers use `uuid7/0` and `unique/0` instead of `Uniq.UUID.uuid7/0` and
  `System.unique_integer/1`. Both dispatch to the module in `config :super_pi, :id_generator`
  (default `SuperPi.Id.System`). Tests set it to `SuperPi.Testing.Id`, which gives each test a
  seeded, repeatable sequence. `test/super_pi/id_audit_test.exs` fails when `lib/` bypasses this
  module.

  Not covered: database sequences (`Storage.next_seq!`) and random secrets or tokens (the
  `:crypto` callers), which must stay unpredictable.
  """

  @doc "Returns a UUIDv7 string."
  @callback uuid7() :: String.t()

  @doc "Returns a positive integer that is unique within the running node."
  @callback unique() :: pos_integer()

  @doc "Returns a float in `0.0..1.0` for jitter. It is not for secrets."
  @callback random() :: float()

  @doc "Returns a UUIDv7 string from the configured generator."
  @spec uuid7() :: String.t()
  def uuid7, do: generator().uuid7()

  @doc "Returns a positive, node-unique integer from the configured generator."
  @spec unique() :: pos_integer()
  def unique, do: generator().unique()

  @doc """
  Returns a float in `0.0..1.0` from the configured generator. Retry backoff uses it as jitter.
  Do not use it for secrets or tokens.
  """
  @spec random() :: float()
  def random, do: generator().random()

  defp generator, do: Application.get_env(:super_pi, :id_generator, SuperPi.Id.System)
end

defmodule SuperPi.Id.System do
  @moduledoc "Production id generator: real UUIDv7 values and VM unique integers."
  @behaviour SuperPi.Id

  @impl true
  def uuid7, do: Uniq.UUID.uuid7()

  @impl true
  def unique, do: System.unique_integer([:positive])

  @impl true
  def random, do: :rand.uniform()
end
