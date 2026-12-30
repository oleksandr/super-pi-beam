defmodule SuperPi.ACPStdioTest do
  use ExUnit.Case, async: true

  @unicode_id "café — Привіт 🌻"
  # Keep the `-e` argument pure ASCII: on Linux with LC_ALL=C, Erlang decodes argv as latin1
  # before Elixir evaluates the script, which would double-encode raw UTF-8 literals in `-e`.
  @unicode_literal ~S("caf\u00E9 \u2014 \u041F\u0440\u0438\u0432\u0456\u0442 \u{1F33B}")

  test "stdio reads and writes Unicode when launched with a C locale" do
    script = """
    :io.setopts(:standard_io, encoding: :latin1)
    SuperPi.ACP.Server.run_stdio()
    IO.puts(:stdio, #{@unicode_literal})
    """

    request = Jason.encode!(%{"jsonrpc" => "2.0", "id" => @unicode_id, "method" => "unknown"})
    output = run_c_locale_elixir(script, request <> "\n")

    assert [reply, @unicode_id] = String.split(output, "\n", trim: true)
    assert Jason.decode!(reply)["id"] == @unicode_id
    assert String.valid?(output)
  end

  test "stdio handles multiple Unicode JSON-RPC requests cleanly under a C locale" do
    script = """
    :io.setopts(:standard_io, encoding: :latin1)
    SuperPi.ACP.Server.run_stdio()
    """

    input =
      Enum.map_join(
        [
          %{"jsonrpc" => "2.0", "id" => "ping-" <> @unicode_id, "method" => "ping"},
          %{"jsonrpc" => "2.0", "id" => @unicode_id, "method" => "unknown/" <> @unicode_id}
        ],
        "\n",
        &Jason.encode!/1
      ) <> "\n"

    output = run_c_locale_elixir(script, input)
    lines = String.split(output, "\n", trim: true)

    assert length(lines) == 2
    assert String.valid?(output)

    [ping_reply, err_reply] = Enum.map(lines, &Jason.decode!/1)
    assert ping_reply == %{"jsonrpc" => "2.0", "id" => "ping-" <> @unicode_id, "result" => %{}}
    assert err_reply["id"] == @unicode_id
    assert err_reply["error"]["code"] == -32601
    assert err_reply["error"]["message"] == "Method not found: unknown/" <> @unicode_id
  end

  defp run_c_locale_elixir(script, stdin_data) do
    paths = Enum.flat_map(:code.get_path(), fn path -> ["-pa", List.to_string(path)] end)

    {:ok, process} =
      Exile.Process.start_link(
        [System.find_executable("elixir") | paths ++ ["-e", script]],
        env: [{"LANG", "C"}, {"LC_ALL", "C"}]
      )

    :ok = Exile.Process.write(process, stdin_data)
    :ok = Exile.Process.close_stdin(process)
    output = read_all(process, "")
    assert {:ok, 0} = Exile.Process.await_exit(process)
    output
  end

  defp read_all(process, output) do
    case Exile.Process.read(process) do
      {:ok, data} -> read_all(process, output <> IO.iodata_to_binary(data))
      :eof -> output
    end
  end
end
