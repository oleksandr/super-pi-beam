defmodule SuperPi.ClockAuditTest do
  @moduledoc """
  Library code reads time only through `SuperPi.Clock`. This test scans `lib/` for direct reads
  and timers, so a new one fails here instead of making a test depend on real time.
  """
  use ExUnit.Case, async: true

  @patterns [
    ~r/DateTime\.utc_now/,
    ~r/NaiveDateTime\.utc_now/,
    ~r/System\.monotonic_time/,
    ~r/System\.system_time/,
    ~r/System\.os_time/,
    ~r/:erlang\.monotonic_time/,
    ~r/:erlang\.system_time/,
    ~r/:os\.system_time/,
    ~r/Process\.send_after/,
    ~r/:timer\.send_after/
  ]

  # {file, count of matches, reason}
  @allowed [
    {"lib/super_pi/clock.ex", 5,
     "SuperPi.Clock.System is the real clock: utc_now, system_ms, two monotonic reads, send_after"}
  ]

  test "no file in lib/ reads time or arms a timer outside the allow-list" do
    root = Path.expand("../..", __DIR__)
    allowed = Map.new(@allowed, fn {file, count, _reason} -> {file, count} end)

    found =
      root
      |> Path.join("lib/**/*.ex")
      |> Path.wildcard()
      |> Enum.map(&{Path.relative_to(&1, root), count_matches(&1)})
      |> Enum.reject(fn {_file, count} -> count == 0 end)
      |> Map.new()

    assert found == allowed,
           "direct time reads in lib/ (file => matches). Use SuperPi.Clock, or extend the " <>
             "allow-list with a reason:\n#{inspect(found, pretty: true)}"
  end

  test "the allow-list has a reason for every entry and lists only SuperPi.Clock" do
    assert [{"lib/super_pi/clock.ex", _count, reason}] = @allowed
    assert reason != ""
  end

  defp count_matches(path) do
    path
    |> File.stream!()
    |> Stream.reject(&String.match?(&1, ~r/^\s*#/))
    |> Enum.sum_by(fn line -> Enum.count(@patterns, &Regex.match?(&1, line)) end)
  end
end
