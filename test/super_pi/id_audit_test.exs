defmodule SuperPi.IdAuditTest do
  use ExUnit.Case, async: true

  # Library code must take ids from `SuperPi.Id`, so tests can seed them. Each entry is
  # `{file, count of matching calls, reason}`.
  @allow_list [
    {"lib/super_pi/id.ex", 2, "the production generator wraps the real calls"}
  ]

  @uuid_funs [:uuid1, :uuid3, :uuid4, :uuid5, :uuid6, :uuid7]

  test "lib/ creates ids only through SuperPi.Id" do
    allowed = Map.new(@allow_list, fn {file, count, _reason} -> {file, count} end)

    found =
      "lib/**/*.ex"
      |> Path.wildcard()
      |> Enum.sort()
      |> Map.new(fn file ->
        {file, file |> File.read!() |> Code.string_to_quoted!() |> count()}
      end)
      |> Enum.reject(fn {_file, n} -> n == 0 end)
      |> Map.new()

    assert found == allowed,
           "Use SuperPi.Id.uuid7/0 or SuperPi.Id.unique/0 instead of a direct id call, " <>
             "or extend the allow-list with a reason. Found (file => calls): " <>
             inspect(found, pretty: true)
  end

  test "the audit detects a direct call" do
    ast = Code.string_to_quoted!("def f, do: [Uniq.UUID.uuid7(), &System.unique_integer/1]")
    assert count(ast) == 2
  end

  defp count(ast) do
    {_, n} =
      Macro.prewalk(ast, 0, fn
        {{:., _, [{:__aliases__, _, [:Uniq, :UUID]}, fun]}, _, _} = node, acc
        when fun in @uuid_funs ->
          {node, acc + 1}

        {{:., _, [{:__aliases__, _, [:Ecto, :UUID]}, fun]}, _, _} = node, acc
        when fun in [:generate, :bingenerate] ->
          {node, acc + 1}

        {{:., _, [{:__aliases__, _, [:System]}, :unique_integer]}, _, _} = node, acc ->
          {node, acc + 1}

        {{:., _, [:erlang, :unique_integer]}, _, _} = node, acc ->
          {node, acc + 1}

        node, acc ->
          {node, acc}
      end)

    n
  end
end
