defmodule SuperPi.Plugins.TodoTest do
  use SuperPi.DataCase, async: false

  alias SuperPi.Durable.Storage
  alias SuperPi.Plugins.Todo

  setup do
    SuperPi.Tools.ensure_catalog_ets!()
    :ok
  end

  describe "todo save failures" do
    test "a failed save is reported as an error, not success" do
      conv = Storage.create_conversation!()

      # Invalid UTF-8 cannot be JSON-encoded, so persisting the todo list fails.
      res =
        Todo.wrap_tool("todo", %{"action" => "add", "text" => <<255, 254>>}, fn _ -> %{} end, %{
          conversation_id: conv.id
        })

      assert res["is_error"] == true, "tool reported success although nothing was persisted"
    end
  end
end
