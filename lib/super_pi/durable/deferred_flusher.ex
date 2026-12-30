defmodule SuperPi.Durable.DeferredFlusher do
  @moduledoc """
  Implements `pi-durable` deferred commit batching (`REQ-DUR-04`, `REQ-DUR-05`).

  Streaming partial tokens and tool stdout commit to `:ets` every `100ms` so UI watchers see
  instant updates, and flush to SQLite/PostgreSQL lazily within `1000ms` or piggyback on the
  next immediate commit of the same conversation (`Storage.commit/2`, option `:drain`). A tick
  with nothing pending commits nothing.
  """
  use GenServer

  require Logger

  alias SuperPi.Clock
  alias SuperPi.Durable.{Doc, Storage}

  @pending_ets :super_pi_deferred_pending
  @default_flush_interval_ms 1_000
  @pending_entries_max 10_000

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Stages a deferred document update in ETS immediately (`100ms` memory path) and schedules
  a lazy database flush within `persist_within_ms` (default `1000ms`).
  """
  def stage_deferred(scope_kind, scope_id, kind, value, key \\ "") when is_map(value) do
    ensure_pending_ets!()
    ets_key = {scope_kind, scope_id, kind, key}
    maybe_evict_pending(ets_key)
    Doc.put_ets_overlay(scope_kind, scope_id, kind, value, 0, key)
    :ets.insert(@pending_ets, {ets_key, value})
    :ok
  end

  defp maybe_evict_pending(key) do
    cap = SuperPi.Config.get(:deferred_pending_entries_max, @pending_entries_max)

    if is_integer(cap) and cap > 0 and not :ets.member(@pending_ets, key) and
         :ets.info(@pending_ets, :size) >= cap do
      batch_size = max(div(cap, 10), 1)

      case :ets.select(@pending_ets, [{{:"$1", :_}, [], [:"$1"]}], batch_size) do
        {keys, _cont} ->
          Enum.each(keys, &:ets.delete(@pending_ets, &1))
          Doc.cache_invalidate(keys)

          Logger.warning(
            "[DeferredFlusher] Evicted #{length(keys)} pending entries at cap #{cap}"
          )

        :"$end_of_table" ->
          :ok
      end
    end
  end

  @doc """
  Flushes all pending deferred ETS updates to Ecto immediately (`REQ-DUR-05`).
  Safe to call inside or outside an existing Ecto transaction.

  Does nothing when no document is pending. An empty commit would still take the global
  sequence row lock, so an idle node would contend with every writer once per tick.
  """
  def flush_now! do
    if pending_count() > 0, do: Storage.commit(fn _seq -> :ok end, drain: :all)
    :ok
  end

  def pending_count do
    ensure_pending_ets!()
    :ets.info(@pending_ets, :size)
  end

  def ensure_pending_ets! do
    case :ets.whereis(@pending_ets) do
      :undefined ->
        :ets.new(@pending_ets, [
          :named_table,
          :public,
          :set,
          read_concurrency: true,
          write_concurrency: true
        ])

      _tid ->
        @pending_ets
    end
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    ensure_pending_ets!()
    Doc.ensure_ets!()

    interval =
      Keyword.get(opts, :flush_interval_ms) ||
        SuperPi.Config.get(:deferred_flush_interval_ms, @default_flush_interval_ms)

    schedule_tick(interval)
    {:ok, %{interval: interval}}
  end

  @impl true
  def terminate(_reason, _state) do
    try do
      flush_now!()
    rescue
      e ->
        Logger.warning("[DeferredFlusher] Shutdown flush failed: #{Exception.message(e)}")
        :ok
    end

    :ok
  end

  @impl true
  def handle_info({:"ETS-TRANSFER", _tab, _from_pid, _data}, state) do
    {:noreply, state}
  end

  @impl true
  def handle_info(:flush_tick, state) do
    try do
      flush_now!()
    rescue
      e ->
        require Logger
        Logger.error("Periodic flush failed: #{Exception.message(e)}")
    end

    schedule_tick(state.interval)
    {:noreply, state}
  end

  defp schedule_tick(interval) do
    Clock.send_after(self(), :flush_tick, interval)
  end
end
