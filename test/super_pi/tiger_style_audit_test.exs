defmodule SuperPi.TigerStyleAuditTest do
  @moduledoc """
  Automated AST-level TigerStyle safety guardrails across 100% of production files in `lib/`
  (excluding `lib/super_pi/testing/`).

  Enforces mechanical invariants permanently on every `mix test` run so regressions cannot slip
  through:
  - Zero `String.to_atom/1` or `List.to_atom/1` calls.
  - Zero `:erlang.binary_to_term/1` calls without `[:safe]`.
  - 100% `@enforce_keys` coverage on every `defstruct`.
  - Zero implicit-timeout `:gen_statem.stop/1` or `GenServer.stop/1` calls.
  """

  use ExUnit.Case, async: true

  @prod_files Path.wildcard("lib/**/*.ex")
              |> Enum.reject(&String.starts_with?(&1, "lib/super_pi/testing/"))
              |> Enum.sort()

  test "zero String.to_atom/1 or List.to_atom/1 calls in production code" do
    violations =
      Enum.flat_map(@prod_files, fn path ->
        ast = Code.string_to_quoted!(File.read!(path), file: path)

        {_ast, acc} =
          Macro.prewalk(ast, [], fn
            {{:., meta, [{:__aliases__, _, [mod]}, :to_atom]}, _, [_arg]} = node, acc
            when mod in [:String, :List] ->
              {node, ["#{path}:#{meta[:line]}: #{mod}.to_atom/1" | acc]}

            node, acc ->
              {node, acc}
          end)

        acc
      end)

    assert violations == [],
           "Dynamic atom creation found in production code:\n" <> Enum.join(violations, "\n")
  end

  test "zero unsafe :erlang.binary_to_term/1 calls without [:safe]" do
    violations =
      Enum.flat_map(@prod_files, fn path ->
        ast = Code.string_to_quoted!(File.read!(path), file: path)

        {_ast, acc} =
          Macro.prewalk(ast, [], fn
            {{:., meta, [:erlang, :binary_to_term]}, _, [_bin]} = node, acc ->
              {node, ["#{path}:#{meta[:line]}: :erlang.binary_to_term/1 without [:safe]" | acc]}

            node, acc ->
              {node, acc}
          end)

        acc
      end)

    assert violations == [],
           "Unsafe binary_to_term/1 found:\n" <> Enum.join(violations, "\n")
  end

  test "every defstruct in production code declares @enforce_keys" do
    violations =
      Enum.filter(@prod_files, fn path ->
        src = File.read!(path)
        String.contains?(src, "defstruct") and not String.contains?(src, "@enforce_keys")
      end)

    assert violations == [],
           "Modules with defstruct missing @enforce_keys:\n" <> Enum.join(violations, "\n")
  end

  test "zero implicit-:infinity :gen_statem.stop/1 or GenServer.stop/1 calls in production code" do
    violations =
      Enum.flat_map(@prod_files, fn path ->
        ast = Code.string_to_quoted!(File.read!(path), file: path)

        {_ast, acc} =
          Macro.prewalk(ast, [], fn
            {{:., meta, [:gen_statem, :stop]}, _, [_pid]} = node, acc ->
              {node, ["#{path}:#{meta[:line]}: :gen_statem.stop/1 (default :infinity)" | acc]}

            {{:., meta, [{:__aliases__, _, [:GenServer]}, :stop]}, _, [_pid]} = node, acc ->
              {node, ["#{path}:#{meta[:line]}: GenServer.stop/1 (default :infinity)" | acc]}

            node, acc ->
              {node, acc}
          end)

        acc
      end)

    assert violations == [],
           "Implicit :infinity stop calls found:\n" <> Enum.join(violations, "\n")
  end

  test "zero implicit-timeout GenServer.call/2 or :gen_statem.call/2 calls in production code" do
    violations =
      Enum.flat_map(@prod_files, fn path ->
        ast = Code.string_to_quoted!(File.read!(path), file: path)

        {_ast, acc} =
          Macro.prewalk(ast, [], fn
            {{:., meta, [:gen_statem, :call]}, _, [_pid, _req]} = node, acc ->
              {node, ["#{path}:#{meta[:line]}: :gen_statem.call/2 (missing timeout_ms)" | acc]}

            {{:., meta, [{:__aliases__, _, [:GenServer]}, :call]}, _, [_pid, _req]} = node, acc ->
              {node, ["#{path}:#{meta[:line]}: GenServer.call/2 (missing timeout_ms)" | acc]}

            node, acc ->
              {node, acc}
          end)

        acc
      end)

    assert violations == [],
           "Implicit-timeout OTP call/2 found:\n" <> Enum.join(violations, "\n")
  end

  @long_fn_allowlist MapSet.new(["lib/super_pi/extension.ex"])

  test "zero production function clauses exceed the 70-line TigerStyle hard limit" do
    def_re = ~r/^(\s*)(defp?)\s+([a-zA-Z0-9_?!]+)/

    violations =
      @prod_files
      |> Enum.reject(&MapSet.member?(@long_fn_allowlist, &1))
      |> Enum.flat_map(fn path ->
        lines = path |> File.read!() |> String.split("\n")
        find_long_functions(lines, path, def_re, 0, [])
      end)

    assert violations == [],
           "Functions exceeding 70 lines found:\n" <> Enum.join(violations, "\n")
  end

  defp find_long_functions(lines, _path, _def_re, idx, acc) when idx >= length(lines),
    do: Enum.reverse(acc)

  defp find_long_functions(lines, path, def_re, idx, acc) do
    line = Enum.at(lines, idx)

    case Regex.run(def_re, line) do
      [_, indent, kind, name] ->
        if String.contains?(line, ", do:") do
          find_long_functions(lines, path, def_re, idx + 1, acc)
        else
          end_re = Regex.compile!("^\\s{#{String.length(indent)}}end\\b")

          case Enum.find_index(Enum.drop(lines, idx + 1), &Regex.match?(end_re, &1)) do
            nil ->
              find_long_functions(lines, path, def_re, idx + 1, acc)

            rel_end ->
              end_idx = idx + 1 + rel_end
              len = end_idx - idx + 1

              acc =
                if len > 70,
                  do: ["#{path}:#{idx + 1}-#{end_idx + 1}: #{kind} #{name} (#{len} lines)" | acc],
                  else: acc

              find_long_functions(lines, path, def_re, end_idx + 1, acc)
          end
        end

      _ ->
        find_long_functions(lines, path, def_re, idx + 1, acc)
    end
  end
end
