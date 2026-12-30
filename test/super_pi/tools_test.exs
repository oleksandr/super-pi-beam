defmodule SuperPi.ToolsTest do
  use ExUnit.Case, async: false
  use ExUnitProperties

  alias SuperPi.Tools

  @table :super_pi_tool_catalog

  setup do
    # Tests below delete the catalog table; make sure it exists again afterwards.
    on_exit(fn ->
      if :ets.whereis(@table) == :undefined, do: Tools.ensure_catalog_ets!()
    end)

    :ok
  end

  defp drop_table do
    if :ets.whereis(@table) != :undefined, do: :ets.delete(@table)
  end

  describe "catalog ETS ownership" do
    test "registered tools survive the exit of the process that created the table" do
      drop_table()

      {pid, ref} =
        spawn_monitor(fn ->
          Tools.register_tool!(%{"name" => "zz_survivor_tool", "description" => "x"}, :direct)
        end)

      assert_receive {:DOWN, ^ref, :process, ^pid, _}, 2_000

      assert :ets.whereis(@table) != :undefined, "catalog table died with its first caller"
      assert [{"zz_survivor_tool", _}] = :ets.lookup(@table, "zz_survivor_tool")
    end

    test "concurrent first callers do not race on :ets.new" do
      drop_table()
      parent = self()

      pids =
        for _ <- 1..50 do
          spawn(fn ->
            receive do
              :go ->
                result =
                  try do
                    Tools.ensure_catalog_ets!()
                    :ok
                  rescue
                    e -> {:raised, e}
                  end

                send(parent, {:done, self(), result})
            end
          end)
        end

      Enum.each(pids, &send(&1, :go))

      results =
        for pid <- pids do
          assert_receive {:done, ^pid, result}, 5_000
          result
        end

      raised = Enum.filter(results, &match?({:raised, _}, &1))

      assert raised == [],
             "#{length(raised)} callers raised, first: #{inspect(List.first(raised))}"
    end
  end

  describe "tool_search" do
    test "does not activate :codemode-only tools via control.add_tools" do
      on_exit(fn ->
        if :ets.whereis(@table) != :undefined, do: :ets.delete(@table, "zz_codemode_only")
      end)

      Tools.register_tool!(
        %{"name" => "zz_codemode_only", "description" => "script only"},
        :codemode
      )

      result = Tools.tool_search("zz_codemode_only")
      added = Enum.map(result["control"]["add_tools"], & &1["name"])

      refute "zz_codemode_only" in added
    end

    test "an empty query does not match every tool" do
      result = Tools.tool_search("")

      assert result["structured_output"]["count"] == 0
      assert result["control"]["add_tools"] == []
    end
  end

  describe "malformed arguments must yield an error result, not raise" do
    @bad_calls [
      {"non-map args", "read", "not a map"},
      {"nil args", "read", nil},
      {"list args", "ls", []},
      {"non-string tool_search query", "tool_search", %{"query" => 123}},
      {"non-string tool_search query (list)", "tool_search", %{"query" => ["a"]}}
    ]

    for {label, tool, args} <- @bad_calls do
      test label do
        outcome =
          try do
            {:ok, Tools.execute(unquote(tool), unquote(Macro.escape(args)))}
          rescue
            e -> {:raised, e}
          end

        assert {:ok, %{"is_error" => true}} = outcome, "got #{inspect(outcome)}"
      end
    end
  end

  describe "find tool honours its declared `pattern`" do
    test "find with pattern \"*.ex\" returns only matching files" do
      dir = Path.join(System.tmp_dir!(), "tools_find_#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf(dir) end)
      File.write!(Path.join(dir, "a.ex"), "")
      File.write!(Path.join(dir, "b.txt"), "")

      result = Tools.execute("find", %{"path" => dir, "pattern" => "*.ex"})

      assert result["structured_output"]["files"] == ["a.ex"]
    end
  end

  describe "property invariants: dispatch and catalog" do
    property "unknown tool names always return normalized structured errors and nil effects" do
      check all(
              suffix <- string(:alphanumeric, min_length: 1, max_length: 24),
              args <-
                map_of(
                  string(:alphanumeric, min_length: 1, max_length: 8),
                  one_of([string(:alphanumeric, max_length: 12), integer(), boolean()]),
                  max_length: 4
                ),
              max_runs: 50
            ) do
        tool_name = "zz_unknown_" <> suffix
        result = Tools.execute(tool_name, args)

        assert result["is_error"] == true
        assert is_binary(result["output"])
        assert is_binary(result["structured_output"]["error"])
        assert result["details"]["error"] == result["structured_output"]["error"]
        assert Tools.effects(tool_name) == nil
      end
    end

    property "registered tool specs normalize schemas and honor exposure modes" do
      exposures = [:direct, :model_only, :codemode, :deferred, :hidden]
      schema_keys = ["parameters", "input_schema", "inputSchema"]

      check all(
              suffix <- string(:alphanumeric, min_length: 4, max_length: 20),
              description <- string(:alphanumeric, max_length: 32),
              exposure <- member_of(exposures),
              schema_key <- member_of(schema_keys),
              max_runs: 50
            ) do
        name = "zz_prop_tool_" <> suffix

        spec = %{
          "name" => name,
          "description" => description,
          schema_key => %{"type" => "object", "properties" => %{}}
        }

        try do
          entry = Tools.register_tool!(spec, exposure)

          assert entry["name"] == name
          assert entry["exposure"] == Atom.to_string(exposure)
          assert is_map(entry["parameters"])
          refute Map.has_key?(entry, "input_schema")
          refute Map.has_key?(entry, "inputSchema")

          active_names = Enum.map(Tools.active_llm_tools(), & &1["name"])
          assert name in active_names == exposure in [:direct, :model_only]

          search_res = Tools.tool_search(name)
          added_names = Enum.map(search_res["control"]["add_tools"], & &1["name"])
          assert name in added_names == exposure in [:direct, :deferred]
        after
          if :ets.whereis(@table) != :undefined, do: :ets.delete(@table, name)
        end
      end
    end

    property "tool_search enforces non-negative integer bounds and never exceeds max_results" do
      check all(
              max_results <- integer(-5..25),
              max_runs: 40
            ) do
        result = Tools.tool_search("read", max_results)

        if max_results < 0 do
          assert result["is_error"] == true
        else
          matches = result["structured_output"]["matches"]
          assert length(matches) <= max_results
          assert result["structured_output"]["count"] == length(matches)
          assert result["control"]["add_tools"] == matches
        end
      end
    end
  end
end
