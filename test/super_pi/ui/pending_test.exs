defmodule SuperPi.UI.PendingTest do
  use ExUnit.Case, async: false

  alias SuperPi.Clock
  alias SuperPi.UI.Pending

  # The table is global, so each test uses conversation ids that no other test uses.
  defp conv, do: System.unique_integer([:positive]) + 1_000_000_000

  test "take/2 returns the note once and removes it" do
    c = conv()
    assert :ok = Pending.put(c, "call-1", %{decision: :ask})
    assert Pending.take(c, "call-1") == %{decision: :ask}
    assert Pending.take(c, "call-1") == nil
  end

  test "take/2 returns nil for a call that has no note" do
    assert Pending.take(conv(), "missing") == nil
  end

  test "notes are keyed by conversation and tool call" do
    a = conv()
    b = conv()
    Pending.put(a, "call", :for_a)
    Pending.put(b, "call", :for_b)
    Pending.put(a, "other", :other_a)

    assert Pending.take(b, "call") == :for_b
    assert Pending.take(a, "call") == :for_a
    assert Pending.take(a, "other") == :other_a
  end

  test "put/3 replaces the note of the same call" do
    c = conv()
    Pending.put(c, "call", :first)
    Pending.put(c, "call", :second)
    assert Pending.take(c, "call") == :second
  end

  test "put/3 drops notes that nobody took within ten minutes" do
    old = conv()
    fresh = conv()

    # An entry stamped before the cutoff, as a note that a blocked call left behind.
    :ets.insert(:super_pi_ui_pending, {{old, "stale"}, :stale, Clock.monotonic_ms() - 700_000})
    Pending.put(fresh, "fresh", :fresh)

    assert Pending.take(old, "stale") == nil
    assert Pending.take(fresh, "fresh") == :fresh
  end

  test "a note younger than the time to live survives a later put/3" do
    young = conv()
    :ets.insert(:super_pi_ui_pending, {{young, "young"}, :young, Clock.monotonic_ms() - 500_000})
    Pending.put(conv(), "x", :x)
    assert Pending.take(young, "young") == :young
  end
end
