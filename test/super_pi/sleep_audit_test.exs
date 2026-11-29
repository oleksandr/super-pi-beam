defmodule SuperPi.SleepAuditTest do
  @moduledoc """
  No test waits with a fixed sleep. A test waits for a state or an event with
  `SuperPi.Testing.Wait`. A fake that simulates a hang blocks on `SuperPi.Testing.Wait.hang/0`
  or on a `receive` for a release message.

  A file is exempt only when it is in `@allowed` with a reason. Keep the list short.
  """
  use ExUnit.Case, async: true

  # Built from parts, so this file does not match its own pattern.
  @sleep ~r/\b(?:Process|:timer)\.sleep\(/

  @allowed %{
    "lib/super_pi/testing/wait.ex" =>
      "The polling primitive: it pauses between two polls of a condition. Every other helper builds on it.",
    "lib/super_pi/testing/clock.ex" =>
      "The process that owns the ETS table blocks for good so the table lives. It is not a wait.",
    "test/support/fake_http_mcp_server.ex" =>
      "A pause between two chunks of one SSE event, so that the client sees them in separate TCP packets. No event marks that.",
    "test/super_pi/mcp/http_plug_test.exs" =>
      "Proves that a request renews the session TTL. It needs real time to pass, until SuperPi.Clock exists."
  }

  defp test_files do
    root = File.cwd!()

    # The test kit lives in lib/super_pi/testing, so it is a test file for this audit.
    ["test/**/*.ex", "test/**/*.exs", "lib/super_pi/testing/**/*.ex"]
    |> Enum.flat_map(&Path.wildcard(Path.join(root, &1)))
    |> Enum.map(&Path.relative_to(&1, root))
    |> Enum.reject(&(&1 == "test/super_pi/sleep_audit_test.exs"))
    |> Enum.sort()
  end

  defp sleeps(path) do
    path
    |> File.stream!()
    |> Stream.with_index(1)
    |> Enum.filter(fn {line, _} ->
      String.match?(line, @sleep) and not String.starts_with?(String.trim_leading(line), "#")
    end)
    |> Enum.map(fn {_, n} -> "#{path}:#{n}" end)
  end

  test "the allow-list is short and every entry has a reason" do
    assert map_size(@allowed) <= 5
    assert Enum.all?(@allowed, fn {_path, reason} -> String.length(reason) > 20 end)
  end

  test "no test file waits with a fixed sleep, except the allowed ones" do
    offenders =
      test_files()
      |> Enum.reject(&Map.has_key?(@allowed, &1))
      |> Enum.flat_map(&sleeps/1)

    assert offenders == [],
           "Replace these sleeps with SuperPi.Testing.Wait helpers or a receive:\n" <>
             Enum.join(offenders, "\n")
  end

  test "every allow-list entry still needs its exemption" do
    stale = for {path, _} <- @allowed, sleeps(path) == [], do: path

    assert stale == [],
           "Remove from the allow-list, the file has no sleep any more: #{inspect(stale)}"
  end
end
