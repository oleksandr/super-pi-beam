defmodule SuperPi.UI.Pending do
  @moduledoc """
  Hands a decision from `before_tool` to `wrap_tool` for the same tool call.

  `before_tool` runs in the conversation machine, `wrap_tool` in the tool task, and the machine
  must not block on a human (it would stop answering `cancel`, `steer`, `get_state` and `compact`).
  So a plugin that wants an answer from a human lets the call through in `before_tool`, leaves a note
  here and asks in `wrap_tool`, which runs in the task. The note is keyed by conversation and tool
  call id. `take/2` removes it. A note that nobody takes (a later plugin blocked the call) expires
  after ten minutes and is dropped on the next `put/3`.
  """

  use GenServer

  require Logger

  alias SuperPi.Clock

  @table :super_pi_ui_pending
  @ttl_ms 600_000
  @sweep_interval_ms 60_000
  @entries_max 10_000

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(_) do
    tid = :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    Clock.send_after(self(), :sweep, @sweep_interval_ms)
    {:ok, tid}
  end

  @impl true
  def handle_info(:sweep, state) do
    sweep()
    Clock.send_after(self(), :sweep, @sweep_interval_ms)
    {:noreply, state}
  end

  def handle_info(other, state) do
    Logger.warning("[UI.Pending] Unexpected message: #{inspect(other)}")
    {:noreply, state}
  end

  @doc "Leaves a note for the tool call."
  @spec put(integer(), term(), term()) :: :ok
  def put(conversation_id, tool_call_id, note) do
    key = {conversation_id, tool_call_id}

    if :ets.member(@table, key) or within_cap?() do
      :ets.insert(@table, {key, note, Clock.monotonic_ms()})
    else
      Logger.warning("[UI.Pending] Dropping note for #{inspect(key)}: table at capacity")
    end

    :ok
  end

  @doc "Removes and returns the note of the tool call, or `nil`."
  @spec take(integer(), term()) :: term() | nil
  def take(conversation_id, tool_call_id) do
    case :ets.take(@table, {conversation_id, tool_call_id}) do
      [{_, note, inserted_at}] ->
        if Clock.monotonic_ms() - inserted_at <= @ttl_ms, do: note, else: nil

      [] ->
        nil
    end
  end

  defp within_cap? do
    cap = SuperPi.Config.get(:ui_pending_entries_max, @entries_max)

    if :ets.info(@table, :size) < cap do
      true
    else
      sweep()
      :ets.info(@table, :size) < cap
    end
  end

  defp sweep do
    cutoff = Clock.monotonic_ms() - @ttl_ms
    :ets.select_delete(@table, [{{:_, :_, :"$1"}, [{:<, :"$1", cutoff}], [true]}])
    :ok
  end
end
