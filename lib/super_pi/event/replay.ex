defmodule SuperPi.Event.Replay do
  @moduledoc """
  The last events of each conversation, for a client that reconnects.

  `SuperPi.Event.publish/1` records every event here with a position: a counter per conversation,
  starting at 1, on the node that publishes (the node of the machine). A client keeps the position
  of the last event it processed and asks for what came after (`since/2`; the RPC method
  `session.watch` takes it as `after_seq`).

  The ring holds `config :super_pi, :event_replay_size` events per conversation (default 256).
  A conversation that publishes nothing for `:event_replay_ttl_ms` (default 10 minutes) loses its
  ring. The positions restart at 1 when the machine moves to another node, so a client that asks
  for a position above the head gets `gap: true` and the whole ring.

  This is not the durable `seq` of `SuperPi.Durable.Storage`: only some events carry that, and it
  is global.
  """

  use GenServer

  require Logger

  alias SuperPi.Clock
  alias SuperPi.Config

  @events :super_pi_event_replay
  @heads :super_pi_event_replay_heads
  @sweep_ms 60_000
  @conversations_max 10_000

  @doc false
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc """
  Records an event and returns its position. Returns `0` (nothing recorded) when the ring is not
  running or the conversation is unknown.
  """
  @spec record(term(), map()) :: non_neg_integer()
  def record(nil, _wire), do: 0

  def record(conversation_id, wire) do
    if :ets.member(@heads, conversation_id) or within_conversation_cap?() do
      now = Clock.monotonic_ms()

      pos =
        :ets.update_counter(@heads, conversation_id, [{2, 1}], {conversation_id, 0, now}) |> hd()

      :ets.insert(@events, {{conversation_id, pos}, wire})
      :ets.update_element(@heads, conversation_id, {3, now})
      size = Config.get(:event_replay_size, 256)
      if pos > size, do: :ets.delete(@events, {conversation_id, pos - size})
      pos
    else
      0
    end
  rescue
    # The table does not exist before the application has started it.
    ArgumentError -> 0
  end

  @doc "The position of the newest event of the conversation, or `0`."
  @spec head(term()) :: non_neg_integer()
  def head(conversation_id) do
    case :ets.lookup(@heads, conversation_id) do
      [{_, pos, _}] -> pos
      [] -> 0
    end
  rescue
    ArgumentError -> 0
  end

  @doc """
  The events with a position above `after_pos`, oldest first, as `{position, wire}`. `gap` is true
  when events were lost: the ring starts after `after_pos + 1`, or `after_pos` is above the head.
  """
  @spec since(term(), non_neg_integer()) :: %{events: [{pos_integer(), map()}], gap: boolean()}
  def since(conversation_id, after_pos) when is_integer(after_pos) and after_pos >= 0 do
    head = head(conversation_id)

    events =
      for pos <- (max(after_pos, head - Config.get(:event_replay_size, 256)) + 1)..head//1,
          [{_, wire}] <- [:ets.lookup(@events, {conversation_id, pos})] do
        {pos, wire}
      end

    first = events |> List.first() |> then(&if(&1, do: elem(&1, 0), else: head + 1))
    %{events: events, gap: after_pos > head or first > after_pos + 1}
  rescue
    ArgumentError -> %{events: [], gap: false}
  end

  # --- Server ---

  @impl GenServer
  def init(_opts) do
    :ets.new(@events, [:named_table, :public, :ordered_set, write_concurrency: true])
    :ets.new(@heads, [:named_table, :public, :set, write_concurrency: true])
    Clock.send_after(self(), :sweep, @sweep_ms)
    {:ok, nil}
  end

  @impl GenServer
  def handle_info(:sweep, state) do
    cutoff = Clock.monotonic_ms() - Config.get(:event_replay_ttl_ms, 600_000)
    sweep_expired(cutoff)
    Clock.send_after(self(), :sweep, @sweep_ms)
    {:noreply, state}
  end

  def handle_info(other, state) do
    Logger.debug("SuperPi.Event.Replay received unexpected message: #{inspect(other)}")
    {:noreply, state}
  end

  defp within_conversation_cap? do
    cap = Config.get(:event_replay_conversations_max, @conversations_max)

    cond do
      cap <= 0 ->
        false

      :ets.info(@heads, :size) < cap ->
        true

      true ->
        cutoff = Clock.monotonic_ms() - Config.get(:event_replay_ttl_ms, 600_000)
        sweep_expired(cutoff)

        if :ets.info(@heads, :size) < cap do
          true
        else
          evict_oldest_conversation()
          :ets.info(@heads, :size) < cap
        end
    end
  end

  defp sweep_expired(cutoff) do
    match_spec = [{{:"$1", :_, :"$2"}, [{:<, :"$2", cutoff}], [:"$1"]}]

    for conversation_id <- :ets.select(@heads, match_spec) do
      :ets.match_delete(@events, {{conversation_id, :_}, :_})
      :ets.delete(@heads, conversation_id)
    end
  end

  defp evict_oldest_conversation do
    oldest =
      :ets.foldl(
        fn
          {conv_id, _pos, last}, nil -> {conv_id, last}
          {conv_id, _pos, last}, {_best_id, best_last} when last < best_last -> {conv_id, last}
          _, best -> best
        end,
        nil,
        @heads
      )

    case oldest do
      {conv_id, _last} ->
        :ets.match_delete(@events, {{conv_id, :_}, :_})
        :ets.delete(@heads, conv_id)

      nil ->
        :ok
    end
  end
end
