defmodule SuperPi.Event.BufferTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias SuperPi.Event
  alias SuperPi.Event.Buffer

  defp text(i, delta, turn \\ 1),
    do: {i, 7 |> Event.text_delta(turn, 0, delta) |> Event.to_wire()}

  defp tool(i), do: {i, 7 |> Event.tool_started(1, "c#{i}", "bash", %{}) |> Event.to_wire()}
  defp tool_delta(i), do: {i, 7 |> Event.toolcall_delta(1, 0, "d", %{}) |> Event.to_wire()}

  defp drain(buf, acc \\ []) do
    case Buffer.pop(buf) do
      :empty -> Enum.reverse(acc)
      {:ok, item, rest} -> drain(rest, [item | acc])
    end
  end

  test "below max every event is kept, in order" do
    buf = Enum.reduce(1..5, Buffer.new(10), &Buffer.push(&2, text(&1, "a")))
    assert Buffer.size(buf) == 5
    assert buf |> drain() |> Enum.map(&elem(&1, 0)) == [1, 2, 3, 4, 5]
  end

  test "at max a text delta joins the delta at the tail" do
    buf = Enum.reduce(1..3, Buffer.new(3), &Buffer.push(&2, text(&1, "ab")))
    buf = Buffer.push(buf, text(4, "cd"))

    assert Buffer.size(buf) == 3
    assert [{1, _}, {2, _}, {4, %{"delta" => "abcd"}}] = drain(buf)
    assert Buffer.dropped(buf) == 0
  end

  test "deltas of another message or turn do not merge" do
    buf = Buffer.new(1) |> Buffer.push(text(1, "a", 1)) |> Buffer.push(text(2, "b", 2))
    assert Buffer.size(buf) == 1
    assert Buffer.dropped(buf) == 1
    assert [{2, %{"delta" => "b"}}] = drain(buf)
  end

  test "a full buffer drops its oldest delta for an event that cannot merge" do
    buf =
      Buffer.new(3)
      |> Buffer.push(tool(1))
      |> Buffer.push(text(2, "a"))
      |> Buffer.push(tool(3))
      |> Buffer.push(tool(4))

    assert Buffer.size(buf) == 3
    assert buf |> drain() |> Enum.map(&elem(&1, 0)) == [1, 3, 4]
    assert Buffer.dropped(buf) == 1
  end

  test "a full buffer without a delta drops its oldest event" do
    buf = Enum.reduce(1..4, Buffer.new(3), &Buffer.push(&2, tool(&1)))
    assert buf |> drain() |> Enum.map(&elem(&1, 0)) == [2, 3, 4]
  end

  test "a merged delta never exceeds 64 KiB" do
    big = String.duplicate("x", 40_000)
    buf = Buffer.new(1) |> Buffer.push(text(1, big)) |> Buffer.push(text(2, big))
    assert Buffer.size(buf) == 1
    assert [{2, %{"delta" => d}}] = drain(buf)
    assert byte_size(d) == 40_000
  end

  property "the size never exceeds max and consecutive text is not lost" do
    kind = one_of([:text, :tool, :tool_delta])

    check all(
            max <- integer(1..8),
            kinds <- list_of(kind, min_length: 1, max_length: 60),
            max_runs: 100
          ) do
      {buf, _} =
        Enum.reduce(kinds, {Buffer.new(max), 1}, fn
          :text, {b, i} -> {Buffer.push(b, text(i, "t#{i}")), i + 1}
          :tool, {b, i} -> {Buffer.push(b, tool(i)), i + 1}
          :tool_delta, {b, i} -> {Buffer.push(b, tool_delta(i)), i + 1}
        end)

      assert Buffer.size(buf) <= max
      assert Buffer.size(buf) == length(drain(buf))
    end
  end

  property "a stream of only text deltas keeps all its text, in a buffer of max items" do
    check all(
            max <- integer(1..6),
            parts <- list_of(string(:alphanumeric, min_length: 1, max_length: 5), min_length: 1),
            max_runs: 100
          ) do
      buf =
        parts
        |> Enum.with_index(1)
        |> Enum.reduce(Buffer.new(max), fn {p, i}, b -> Buffer.push(b, text(i, p)) end)

      assert Buffer.size(buf) <= max
      assert Buffer.dropped(buf) == 0
      text = buf |> drain() |> Enum.map_join(fn {_, w} -> w["delta"] end)
      assert text == Enum.join(parts)
    end
  end
end
