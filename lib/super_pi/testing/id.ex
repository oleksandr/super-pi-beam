# Compiled only for tests, or when the host app sets `config :super_pi, :testing, true`.
if Mix.env() == :test or Application.compile_env(:super_pi, :testing, false) do
  defmodule SuperPi.Testing.Id do
    @moduledoc """
    Seeded id generator for tests. Set `config :super_pi, :id_generator, SuperPi.Testing.Id`
    (done in `config/test.exs`), then call `install/2` in a test or its `setup`.

        setup do
          SuperPi.Testing.Id.install(42)
        end

    The same seed gives the same sequence in every run. `uuid7/0` values are valid UUIDv7 strings
    whose 48-bit timestamp field is the call counter, so they sort in creation order. `unique/0`
    returns a seed-derived base plus the call counter.

    ## Scope

    An installation belongs to the installing process. A call finds it by looking at the calling
    process, then its `$callers`, then its `$ancestors`. Tasks started with `Task` and children of
    the test process therefore share the test's sequence, and concurrent tests stay isolated.

    Processes outside the test's process tree, such as a conversation machine that
    `Locator.ensure_started!` starts under a supervisor, do not see it. Pass `global: true` to make
    the installation the fallback for them. Only one test at a time may hold the global scope, so
    use it from `async: false` tests.

    A process that finds no installation gets real ids from `SuperPi.Id.System`.

    `random/0` is the exception. A process with no installation gets `1.0`, the top of the range.
    A retry backoff then has no jitter and equals its ceiling, so a test can assert an exact delay.
    A test that wants jitter calls `install/2`; the sequence of `random/0` is then seeded.

    Two tests that use the same seed at the same time share tmp-file names derived from
    `unique/0`. Give concurrent tests different seeds.
    """
    @behaviour SuperPi.Id

    @table __MODULE__

    @doc """
    Installs a seeded sequence for the calling process. Removed when the process exits.

    Options: `global: true` also serves processes outside the process tree (see moduledoc).
    Installing again replaces the sequence and restarts the counters.
    """
    @spec install(term(), keyword()) :: :ok
    def install(seed \\ 0, opts \\ []) do
      keeper = ensure_keeper()
      key = if Keyword.get(opts, :global, false), do: :global, else: self()

      ref = make_ref()
      send(keeper, {:track, self(), key, ref, self()})

      receive do
        {^ref, :tracked} -> :ok
      end

      # Row layout: {key, seed, uuid_counter, unique_counter, random_counter}.
      :ets.insert(@table, {key, seed, 0, 0, 0})
      :ok
    end

    @impl SuperPi.Id
    def uuid7 do
      case lookup() do
        {key, seed} -> format_uuid7(seed, :ets.update_counter(@table, key, {3, 1}))
        nil -> SuperPi.Id.System.uuid7()
      end
    end

    @impl SuperPi.Id
    def unique do
      case lookup() do
        {key, seed} ->
          :erlang.phash2(seed, 1_000_000) * 1_000_000_000 +
            :ets.update_counter(@table, key, {4, 1})

        nil ->
          SuperPi.Id.System.unique()
      end
    end

    @impl SuperPi.Id
    def random do
      case lookup() do
        {key, seed} ->
          n = :ets.update_counter(@table, key, {5, 1})

          <<bits::53, _::bits>> =
            :crypto.hash(:sha256, :erlang.term_to_binary({seed, :random, n}))

          bits / 9_007_199_254_740_992

        nil ->
          1.0
      end
    end

    defp lookup do
      if :ets.whereis(@table) == :undefined do
        nil
      else
        candidates =
          [self() | Process.get(:"$callers", [])] ++ Process.get(:"$ancestors", []) ++ [:global]

        Enum.find_value(candidates, fn key ->
          case :ets.lookup(@table, key) do
            [{^key, seed, _, _, _}] -> {key, seed}
            [] -> nil
          end
        end)
      end
    end

    defp format_uuid7(seed, n) do
      <<ra::12, rb::62, _::bits>> = :crypto.hash(:sha256, :erlang.term_to_binary({seed, n}))
      Uniq.UUID.to_string(<<n::48, 7::4, ra::12, 2::2, rb::62>>)
    end

    # The table needs a long-lived owner. The keeper also deletes the rows of dead owners.
    defp ensure_keeper do
      case Process.whereis(@table) do
        nil -> start_keeper()
        pid -> pid
      end
    end

    defp start_keeper do
      parent = self()
      ref = make_ref()

      {pid, mon} =
        spawn_monitor(fn ->
          try do
            Process.register(self(), @table)
            :ets.new(@table, [:named_table, :public, :set, write_concurrency: true])
            send(parent, {ref, :up})
            keep(%{})
          rescue
            # Another process won the race to create the keeper.
            ArgumentError -> :ok
          end
        end)

      receive do
        {^ref, :up} ->
          Process.demonitor(mon, [:flush])
          pid

        {:DOWN, ^mon, :process, ^pid, _} ->
          ensure_keeper()
      end
    end

    defp keep(monitors) do
      receive do
        {:track, owner, key, ref, from} ->
          mon = Process.monitor(owner)
          send(from, {ref, :tracked})
          keep(Map.put(monitors, mon, key))

        {:DOWN, mon, :process, _pid, _reason} ->
          {key, rest} = Map.pop(monitors, mon)
          if key, do: :ets.delete(@table, key)
          keep(rest)
      end
    end
  end
end
