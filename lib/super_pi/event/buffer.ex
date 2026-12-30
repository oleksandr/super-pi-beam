defmodule SuperPi.Event.Buffer do
  @moduledoc """
  A bounded FIFO of events for one slow subscriber.

  Each item is `{position, wire}`. Below `max` items every event is kept. At `max`:

  1. A `text_delta` or `thinking_delta` joins the delta at the tail when both continue the same
     message (same type, `index` and `turn_id`). The text is concatenated and the position is the
     newer one. The buffer does not grow, and a client that renders the text sees all of it.
  2. Any other event is appended and the buffer drops its oldest delta (any kind), because a delta
     is also in the final `message_completed` event. When there is no delta left, the oldest item
     goes, and `dropped/1` counts it.

  So the buffer holds at most `max` items, and a merged delta holds at most 64 KiB of text. The
  memory of a subscriber is bounded, whatever the speed of its client.
  """

  @max_delta_bytes 64 * 1024
  @coalescible ~w(text_delta thinking_delta)
  @deltas ~w(text_delta thinking_delta toolcall_delta)

  @enforce_keys [:queue, :max]
  defstruct queue: nil, size: 0, max: 1_000, dropped: 0

  @type item :: {non_neg_integer(), map()}
  @type t :: %__MODULE__{
          queue: :queue.queue(item()),
          size: non_neg_integer(),
          max: pos_integer(),
          dropped: non_neg_integer()
        }

  @doc "An empty buffer that holds `max` items before it coalesces or drops."
  @spec new(pos_integer()) :: t()
  def new(max) when is_integer(max) and max > 0, do: %__MODULE__{max: max, queue: :queue.new()}

  @doc "The number of items."
  @spec size(t()) :: non_neg_integer()
  def size(%__MODULE__{size: size}), do: size

  @doc "The number of events that were dropped because nothing could be merged."
  @spec dropped(t()) :: non_neg_integer()
  def dropped(%__MODULE__{dropped: dropped}), do: dropped

  @doc "Adds an item at the tail."
  @spec push(t(), item()) :: t()
  def push(%__MODULE__{size: size, max: max} = buf, item) when size < max, do: append(buf, item)

  def push(%__MODULE__{} = buf, {pos, wire} = item) do
    case :queue.out_r(buf.queue) do
      {{:value, {_, tail}}, rest} ->
        case merge(tail, wire) do
          {:ok, merged} -> %{buf | queue: :queue.in({pos, merged}, rest)}
          :error -> buf |> drop_one() |> append(item)
        end

      {:empty, _} ->
        append(buf, item)
    end
  end

  @doc "Removes the oldest item. Returns `{:ok, item, buffer}` or `:empty`."
  @spec pop(t()) :: {:ok, item(), t()} | :empty
  def pop(%__MODULE__{} = buf) do
    case :queue.out(buf.queue) do
      {{:value, item}, rest} -> {:ok, item, %{buf | queue: rest, size: buf.size - 1}}
      {:empty, _} -> :empty
    end
  end

  @doc """
  Joins `new` to `tail` when both are deltas of the same message: `{:ok, merged}`, else `:error`.
  Also used by the RPC watch queue.
  """
  @spec merge(map(), map()) :: {:ok, map()} | :error
  def merge(
        %{"type" => type, "index" => idx, "turn_id" => turn, "delta" => a} = tail,
        %{"type" => type, "index" => idx, "turn_id" => turn, "delta" => b}
      )
      when type in @coalescible and is_binary(a) and is_binary(b) and
             byte_size(a) + byte_size(b) <= @max_delta_bytes do
    {:ok, %{tail | "delta" => a <> b}}
  end

  def merge(_tail, _new), do: :error

  defp append(buf, item), do: %{buf | queue: :queue.in(item, buf.queue), size: buf.size + 1}

  # The oldest delta goes. A buffer without a delta loses its oldest item.
  defp drop_one(buf) do
    items = :queue.to_list(buf.queue)

    {kept, dropped} =
      case Enum.find_index(items, fn {_, w} -> w["type"] in @deltas end) do
        nil -> {tl(items), 1}
        idx -> {List.delete_at(items, idx), 1}
      end

    %{buf | queue: :queue.from_list(kept), size: buf.size - 1, dropped: buf.dropped + dropped}
  end
end
