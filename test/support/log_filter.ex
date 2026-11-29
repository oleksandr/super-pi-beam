defmodule SuperPi.TestSupport.LogFilter do
  @moduledoc """
  Console log filter for the test run.

  `capture_log: true` hides the logs of test processes. A SQLite connection is a process the
  test does not own: when a test process exits during a query, the connection logs a
  "disconnected" error that no test can capture. The message is expected, so the filter drops it.
  """

  @doc "Adds the filter to the default console handler."
  @spec install() :: :ok
  def install do
    _ = :logger.add_handler_filter(:default, :super_pi_test_noise, {&filter/2, []})
    :ok
  end

  @doc false
  @spec filter(:logger.log_event(), term()) :: :logger.filter_return()
  def filter(%{msg: msg}, _extra) do
    if noise?(flatten(msg)), do: :stop, else: :ignore
  end

  defp noise?(text), do: String.contains?(text, "disconnected: ** (DBConnection.ConnectionError)")

  defp flatten({:string, chardata}), do: IO.chardata_to_string(chardata)
  defp flatten({format, args}) when is_list(args), do: safe_format(format, args)
  defp flatten(_report), do: ""

  defp safe_format(format, args) do
    format |> :io_lib.format(args) |> IO.chardata_to_string()
  rescue
    _ -> ""
  end
end
