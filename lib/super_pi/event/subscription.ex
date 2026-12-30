defmodule SuperPi.Event.Subscription do
  @moduledoc """
  One subscriber of one conversation's events, with a bounded buffer between the publisher and a
  slow consumer.

  A consumer that blocks on a slow client (an SSE loop in `send_chunked`, an RPC loop in
  `:gen_tcp.send`) does not read its mailbox. Before this module, every token delta of the run
  piled up there without a limit. Now the consumer subscribes with `SuperPi.Event.subscribe/2`,
  and this process receives the events for it:

  - It passes an event on as `{:conversation_event, conversation_id, wire}` (with `positions: true`
    the wire map has the replay position under `"stream_seq"`) while the consumer has fewer than
    `config :super_pi, :event_consumer_window` messages in its mailbox (default 100).
  - Otherwise it keeps the event in a `SuperPi.Event.Buffer` of `:event_buffer_max` items (default
    1000) that merges consecutive text deltas, and tries again every 5 ms.

  So the consumer mailbox and this buffer are both bounded. The process stops when the consumer
  exits.
  """

  use GenServer
  require Logger

  alias SuperPi.Clock
  alias SuperPi.Config
  alias SuperPi.Event.Buffer

  @scope SuperPi.EventWatchers
  @retry_ms 5

  @doc false
  def child_spec(opts) do
    %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}, restart: :temporary}
  end

  @doc false
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc """
  Sends an event to every subscription of the conversation, on every node. Only a node that has a
  subscription gets a message.
  """
  @spec relay(term(), non_neg_integer(), map()) :: :ok
  def relay(conversation_id, position, wire) do
    for pid <- :pg.get_members(@scope, group(conversation_id)) do
      send(pid, {:event_at, conversation_id, position, wire})
    end

    :ok
  rescue
    # The process group scope does not exist before the application has started it.
    ArgumentError -> :ok
  end

  @doc false
  def group(conversation_id), do: {:events, conversation_id}

  @doc false
  def scope, do: @scope

  @doc "The number of subscriptions of the conversation on all nodes."
  @spec count(term()) :: non_neg_integer()
  def count(conversation_id), do: length(:pg.get_members(@scope, group(conversation_id)))

  # --- Server ---

  @impl GenServer
  def init(opts) do
    consumer = Keyword.fetch!(opts, :consumer)
    conversation_id = Keyword.fetch!(opts, :conversation_id)
    Process.monitor(consumer)
    :ok = :pg.join(@scope, group(conversation_id), self())

    {:ok,
     %{
       consumer: consumer,
       conversation_id: conversation_id,
       positions?: Keyword.get(opts, :positions, false),
       buffer: Buffer.new(Config.get(:event_buffer_max, 1_000)),
       window: Config.get(:event_consumer_window, 100),
       timer?: false
     }}
  end

  @impl GenServer
  def handle_info({:event_at, _conv, position, wire}, state) do
    state = %{state | buffer: Buffer.push(state.buffer, {position, wire})}
    {:noreply, if(state.timer?, do: state, else: drain(state))}
  end

  def handle_info(:retry, state), do: {:noreply, drain(%{state | timer?: false})}

  def handle_info({:DOWN, _ref, :process, consumer, _reason}, %{consumer: consumer} = state),
    do: {:stop, :normal, state}

  def handle_info(other, state) do
    Logger.debug("[Event.Subscription] ignoring unexpected message: #{inspect(other)}")
    {:noreply, state}
  end

  @impl GenServer
  def handle_call(:stats, _from, state) do
    {:reply, %{buffered: Buffer.size(state.buffer), dropped: Buffer.dropped(state.buffer)}, state}
  end

  # Passes events on while the consumer keeps up. A consumer that does not leaves them in the
  # buffer, and a timer looks again.
  defp drain(state) do
    case Buffer.pop(state.buffer) do
      :empty ->
        state

      {:ok, {position, wire}, rest} ->
        case Process.info(state.consumer, :message_queue_len) do
          {:message_queue_len, len} when len < state.window ->
            deliver(state, position, wire)
            drain(%{state | buffer: rest})

          {:message_queue_len, _} ->
            schedule_retry(state)

          nil ->
            state
        end
    end
  end

  defp schedule_retry(state) do
    Clock.send_after(self(), :retry, @retry_ms)
    %{state | timer?: true}
  end

  defp deliver(%{positions?: true} = state, position, wire),
    do:
      send(
        state.consumer,
        {:conversation_event, state.conversation_id, Map.put(wire, "stream_seq", position)}
      )

  defp deliver(state, _position, wire),
    do: send(state.consumer, {:conversation_event, state.conversation_id, wire})
end
