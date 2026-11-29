defmodule SuperPi.Plugins.CustomCompactionTest do
  use SuperPi.DataCase, async: false

  alias SuperPi.Plugins.CustomCompaction

  setup do
    SuperPi.Tools.ensure_catalog_ets!()
    :ok
  end

  describe "CustomCompaction summary" do
    # Shapes persisted by machine.ex: assistant tool_call blocks carry the
    # arguments, the tool entry has name/content/details but no "arguments".
    defp entries do
      [
        %{
          id: 1,
          kind: "pi.message",
          data: %{
            "role" => "assistant",
            "content" => [
              %{
                "type" => "tool_call",
                "id" => "c1",
                "name" => "write",
                "arguments" => %{"path" => "lib/changed.ex"}
              }
            ]
          }
        },
        %{
          id: 2,
          kind: "pi.message",
          data: %{
            "role" => "tool",
            "tool_call_id" => "c1",
            "name" => "write",
            "content" => "ok",
            "details" => nil
          }
        }
      ]
    end

    test "summary lists files modified by write/edit tool calls" do
      assert CustomCompaction.build_milestone_summary(entries()) =~ "lib/changed.ex"
    end

    test "a caller-supplied opts[:summary] is honoured" do
      assert {:compacted, "my summary", _} =
               CustomCompaction.before_compact(
                 %{entries: entries(), opts: [summary: "my summary"]},
                 %{}
               )
    end
  end
end
