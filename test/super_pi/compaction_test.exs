defmodule SuperPi.CompactionTest do
  use SuperPi.DataCase, async: false

  use ExUnitProperties

  alias SuperPi.Compaction

  alias SuperPi.Durable.{Context, Storage}

  import Ecto.Query

  alias SuperPi.Conversation.Machine

  alias SuperPi.Durable.Schemas.Entry

  alias SuperPi.TestSupport.Faults

  alias SuperPi.Workers.CompactionWorker

  describe "Property-Based Tests: 4-Mode Compaction & Cut-Point Tool-Pair Invariants (REQ-PBT-06)" do
    property "find_safe_cut_point never splits an assistant tool_call from its following tool result entries" do
      check all(
              turns <-
                list_of(
                  tuple({
                    member_of([:plain_turn, :tool_turn]),
                    string(:alphanumeric, min_length: 10, max_length: 80),
                    integer(1..3)
                  }),
                  min_length: 3,
                  max_length: 10
                ),
              keep_recent_tokens <- integer(10..500),
              max_runs: 40
            ) do
        conv = Storage.create_conversation!()

        Enum.with_index(turns, fn {kind, text, tool_count}, turn_idx ->
          Storage.append_entry!(conv.id, "pi.message", %{
            "role" => "user",
            "content" => [%{"type" => "text", "text" => "user_#{turn_idx}_#{text}"}]
          })

          case kind do
            :plain_turn ->
              Storage.append_entry!(conv.id, "pi.message", %{
                "role" => "assistant",
                "content" => [%{"type" => "text", "text" => "asst_#{turn_idx}_#{text}"}]
              })

            :tool_turn ->
              tool_calls =
                for i <- 1..tool_count do
                  %{
                    "type" => "tool_call",
                    "id" => "call_#{turn_idx}_#{i}",
                    "name" => "read",
                    "arguments" => %{"path" => "/tmp/f_#{i}"}
                  }
                end

              Storage.append_entry!(conv.id, "pi.message", %{
                "role" => "assistant",
                "content" => tool_calls
              })

              for i <- 1..tool_count do
                Storage.append_entry!(conv.id, "pi.message", %{
                  "role" => "tool",
                  "tool_call_id" => "call_#{turn_idx}_#{i}",
                  "name" => "read",
                  "content" => "result_#{turn_idx}_#{i}_#{text}"
                })
              end
          end
        end)

        {visible, _} = Context.visible_entries_with_graph(conv.id)

        {_prefix, tail, head_entry_id} =
          Compaction.find_safe_cut_point(visible, keep_recent_tokens)

        assert is_integer(head_entry_id)
        assert hd(tail).id == head_entry_id

        # INVARIANT 1: The kept tail MUST NEVER start with an orphaned `role == "tool"` message
        refute match?(%{kind: "pi.message", data: %{"role" => "tool"}}, hd(tail))

        # INVARIANT 2: Every `role == "tool"` entry in `tail` must have its matching `tool_call` assistant message in `tail`
        kept_tool_call_ids =
          tail
          |> Enum.filter(&(&1.kind == "pi.message" and &1.data["role"] == "assistant"))
          |> Enum.flat_map(fn e ->
            (e.data["content"] || [])
            |> Enum.filter(&(&1["type"] == "tool_call"))
            |> Enum.map(& &1["id"])
          end)
          |> MapSet.new()

        tail
        |> Enum.filter(&(&1.kind == "pi.message" and &1.data["role"] == "tool"))
        |> Enum.each(fn tool_entry ->
          assert MapSet.member?(kept_tool_call_ids, tool_entry.data["tool_call_id"])
        end)
      end
    end

    # R24: a history from before the machine deferred `:write` can hold a user entry between a tool
    # call and its result. A cut at that entry, or just after it, must not keep the result alone.
    test "the cut never keeps a tool result whose call a user entry separates from it" do
      conv = Storage.create_conversation!()

      msg = fn role, extra ->
        Storage.append_entry!(conv.id, "pi.message", Map.merge(%{"role" => role}, extra))
      end

      text = fn t -> %{"content" => [%{"type" => "text", "text" => t}]} end

      msg.("user", text.("q"))
      msg.("assistant", text.("a"))
      msg.("user", text.("go"))

      msg.("assistant", %{
        "content" => [%{"type" => "tool_call", "id" => "c1", "name" => "t", "arguments" => %{}}]
      })

      msg.("user", text.("written while the tool ran"))

      msg.("tool", %{
        "tool_call_id" => "c1",
        "name" => "t",
        "content" => "done"
      })

      msg.("assistant", text.("end"))

      {visible, _} = Context.visible_entries_with_graph(conv.id)

      call_entry =
        Enum.find(visible, &match?(%{data: %{"content" => [%{"type" => "tool_call"}]}}, &1))

      # Every budget: from "keep one entry" to "keep everything".
      for keep <- [1, 5, 20, 40, 80, 10_000] do
        {prefix, tail, head_id} = Compaction.find_safe_cut_point(visible, keep)
        assert hd(tail).id == head_id
        assert prefix ++ tail == visible

        kept_results = Enum.filter(tail, &(&1.data["role"] == "tool"))

        if kept_results != [] do
          assert call_entry.id in Enum.map(tail, & &1.id),
                 "keep #{keep}: the tail keeps the result of c1 without its call"
        end
      end
    end

    test "supports manual, threshold, background (Oban), and overflow compaction modes and updates Context.derive" do
      conv = Storage.create_conversation!()

      for i <- 1..6 do
        Storage.append_entry!(conv.id, "pi.message", %{
          "role" => "user",
          "content" => [
            %{"type" => "text", "text" => "Question #{i} " <> String.duplicate("x", 100)}
          ]
        })

        Storage.append_entry!(conv.id, "pi.message", %{
          "role" => "assistant",
          "content" => [
            %{"type" => "text", "text" => "Answer #{i} " <> String.duplicate("y", 100)}
          ]
        })
      end

      # Check threshold policy with a low window
      assert {:threshold, _} =
               Compaction.check_policy(conv.id, context_window: 100, reserve_tokens: 50)

      assert {:background, _} =
               Compaction.check_policy(conv.id, context_window: 50_000, background_tokens: 50)

      # Execute threshold compaction keeping only ~100 tokens
      {:ok, res} = Compaction.compact!(conv.id, :threshold, keep_recent_tokens: 100)
      assert res.mode == :threshold
      assert res.compacted_count > 0
      assert res.kept_count > 0

      derived = Context.derive(conv.id)
      # First derived message after compaction is the synthetic compaction summary message
      first_msg = hd(derived.messages)
      assert String.contains?(Jason.encode!(first_msg), "threshold compaction summary")
      assert length(derived.messages) == res.kept_count + 1

      # Enqueue background compaction job via Oban
      assert {:enqueued, job} =
               Compaction.compact!(conv.id, :background, enqueue: true, keep_recent_tokens: 80)

      assert job.queue == "compaction"
    end
  end

  defp msg!(conv_id, role, text) do
    Storage.append_entry!(conv_id, "pi.message", %{
      "role" => role,
      "content" => [%{"type" => "text", "text" => text}]
    })
  end

  defp text_pairs!(conv_id, n) do
    for i <- 1..n do
      msg!(conv_id, "user", "user #{i} " <> String.duplicate("u", 400))
      msg!(conv_id, "assistant", "assistant #{i} " <> String.duplicate("a", 400))
    end
  end

  defp tool_turn!(conv_id) do
    msg!(conv_id, "user", "please read the file")

    Storage.append_entry!(conv_id, "pi.message", %{
      "role" => "assistant",
      "content" => [
        %{"type" => "tool_call", "id" => "c1", "name" => "read", "arguments" => %{"path" => "/x"}}
      ]
    })

    Storage.append_entry!(conv_id, "pi.message", %{
      "role" => "tool",
      "tool_call_id" => "c1",
      "name" => "read",
      "content" => "file contents",
      "is_error" => false
    })
  end

  defp compaction_entries(conv_id) do
    Repo.all(from(e in Entry, where: e.conversation_id == ^conv_id and e.kind == "pi.compaction"))
  end

  defp orphan_tool_messages(messages) do
    {orphans, _seen} =
      Enum.reduce(messages, {[], MapSet.new()}, fn
        %{"role" => "assistant", "content" => c}, {orph, seen} when is_list(c) ->
          ids = for %{"type" => "tool_call", "id" => id} <- c, do: id
          {orph, Enum.reduce(ids, seen, &MapSet.put(&2, &1))}

        %{"role" => "tool", "tool_call_id" => id}, {orph, seen} ->
          if MapSet.member?(seen, id), do: {orph, seen}, else: {[id | orph], seen}

        _, acc ->
          acc
      end)

    orphans
  end

  describe "Machine :default compaction uses SuperPi.Compaction" do
    setup do
      Process.flag(:trap_exit, true)
      :ok
    end

    setup do
      conv = Storage.create_conversation!()
      tool_turn!(conv.id)
      {:ok, pid} = Machine.start_link(conversation_id: conv.id)
      %{conv: conv, pid: pid}
    end

    test "derived context after compaction has no orphan role=tool message", %{
      conv: conv,
      pid: pid
    } do
      assert {:ok, _} = Machine.compact(pid)

      messages = Context.derive(conv.id).messages

      assert orphan_tool_messages(messages) == [],
             "orphan tool results after compaction: #{inspect(messages)}"
    end

    test "summary is a real summary, not the 'Compacted N entries.' stub", %{conv: conv, pid: pid} do
      assert {:ok, %{summary: summary}} = Machine.compact(pid)

      refute summary =~ ~r/^Compacted \d+ entries\.$/, "stub summary: #{inspect(summary)}"
      assert [%Entry{data: %{"summary" => ^summary}}] = compaction_entries(conv.id)
    end
  end

  describe "CompactionWorker creates a compaction entry" do
    setup do
      Process.flag(:trap_exit, true)
      :ok
    end

    test "perform_job creates a pi.compaction entry" do
      conv = Storage.create_conversation!()
      text_pairs!(conv.id, 6)

      assert :ok =
               Oban.Testing.perform_job(
                 CompactionWorker,
                 %{"conversation_id" => conv.id, "keep_recent_tokens" => 200},
                 []
               )

      assert [_ | _] = compaction_entries(conv.id), "worker did not compact the conversation"
    end
  end

  describe "check_policy triggers compaction in a run" do
    setup do
      Process.flag(:trap_exit, true)
      :ok
    end

    test "a run that pushes the conversation over the default threshold triggers compaction" do
      # NOTE: no configuration hook exists on the machine, so this uses the default
      # context window (200_000 tokens) with a ~225k-token history.
      conv = Storage.create_conversation!()
      msg!(conv.id, "user", String.duplicate("x", 900_000))
      msg!(conv.id, "assistant", "ack")

      {:ok, pid} =
        Machine.start_link(
          conversation_id: conv.id,
          llm_responder: fn _p, _c -> {:ok, Faults.text_msg("ok")} end
        )

      assert {:ok, _} = Machine.submit(pid, "next", timeout: 5_000)
      assert [_ | _] = compaction_entries(conv.id), "no compaction after exceeding the threshold"
      # Compacted history no longer counts toward the threshold.
      assert :none = Compaction.check_policy(conv.id)
    end
  end

  describe "compaction scans only the visible slice" do
    setup do
      Process.flag(:trap_exit, true)
      :ok
    end

    setup do
      conv = Storage.create_conversation!()
      text_pairs!(conv.id, 5)
      %{conv: conv}
    end

    test "check_policy stops counting hidden entries after a compaction", %{conv: conv} do
      opts = [context_window: 1_000, reserve_tokens: 0, background_tokens: 1_000_000_000]
      assert {:threshold, _} = Compaction.check_policy(conv.id, opts)

      assert {:ok, _} = Compaction.compact!(conv.id, :manual, keep_recent_tokens: 300)

      assert Compaction.check_policy(conv.id, opts) == :none,
             "hidden (compacted) entries are still counted"
    end

    test "second compact! does not re-scan the hidden prefix", %{conv: conv} do
      assert {:ok, _} = Compaction.compact!(conv.id, :manual, keep_recent_tokens: 300)
      active = length(Context.derive(conv.id).active_entries)

      assert {:ok, second} = Compaction.compact!(conv.id, :manual, keep_recent_tokens: 300)

      assert second.compacted_count <= active,
             "compactedCount #{second.compacted_count} exceeds the #{active} active entries"
    end

    test "a large keep_recent_tokens cannot move the head before an earlier compaction head", %{
      conv: conv
    } do
      assert {:ok, first} = Compaction.compact!(conv.id, :manual, keep_recent_tokens: 300)
      assert {:ok, second} = Compaction.compact!(conv.id, :manual, keep_recent_tokens: 100_000)

      assert second.head_entry_id >= first.head_entry_id,
             "earlier compacted history un-hidden: #{first.head_entry_id} -> #{second.head_entry_id}"
    end
  end

  describe "compacting a trivial conversation" do
    setup do
      Process.flag(:trap_exit, true)
      :ok
    end

    test "<= 1 message returns {:ok, :noop} and appends no entry" do
      conv = Storage.create_conversation!()
      msg!(conv.id, "user", "only message")

      assert Compaction.compact!(conv.id, :manual) == {:ok, :noop}
      assert compaction_entries(conv.id) == []
    end
  end
end
