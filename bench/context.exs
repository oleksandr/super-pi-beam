# Entries read per LLM step on a long tool loop (finding R10, task T29).
#
#     SUPER_PI_AUTO_MIGRATE=true mix run bench/context.exs
#
# Settings (environment): STEPS (default 600) tool-loop steps, each stores an assistant message
# with a tool call and its result. COMPACT_EVERY (default 100) stores a compaction every N steps
# that keeps the last KEEP (default 10) steps. COMPACT_EVERY=0 never compacts.
#
# At each step the script runs both reads that the machine can do before a request: the full read
# (`visible_entries_with_graph/1`, the code before T29) and `visible_entries_for_context/1`, each
# followed by `Context.derive/2`. It reports the entries each read loaded, the time per step, and
# checks that both derive the same messages.

alias SuperPi.Durable.{Context, Storage}

env_int = fn name, default -> String.to_integer(System.get_env(name) || "#{default}") end
steps = env_int.("STEPS", 600)
compact_every = env_int.("COMPACT_EVERY", 100)
keep = env_int.("KEEP", 10)

IO.puts("steps=#{steps} compact_every=#{compact_every} keep=#{keep}")

conv = Storage.create_conversation!()

Context.ensure_system_state!(
  conv.id,
  [%{"id" => "core", "content" => "You are a coding agent."}],
  [%{"name" => "read", "description" => "Read a file"}]
)

timed = fn fun ->
  t0 = System.monotonic_time(:microsecond)
  result = fun.()
  {System.monotonic_time(:microsecond) - t0, result}
end

full_read = fn ->
  visible = Context.visible_entries_with_graph(conv.id)
  {length(elem(visible, 0)), Context.derive(conv.id, visible)}
end

pruned_read = fn ->
  visible = Context.visible_entries_for_context(conv.id)
  {length(elem(visible, 0)), Context.derive(conv.id, visible)}
end

result =
  Enum.reduce(1..steps, %{full: {0, 0}, pruned: {0, 0}, ids: []}, fn n, acc ->
    call_id = "call-#{n}"

    first =
      Storage.append_entry!(conv.id, "pi.message", %{
        "role" => "assistant",
        "content" => [
          %{"type" => "tool_call", "id" => call_id, "name" => "read", "arguments" => %{}}
        ]
      })

    Storage.append_entry!(conv.id, "pi.message", %{
      "role" => "tool",
      "tool_call_id" => call_id,
      "name" => "read",
      "content" => String.duplicate("x", 400)
    })

    ids = [first.id | acc.ids]

    if compact_every > 0 and rem(n, compact_every) == 0 do
      head = Enum.at(ids, keep - 1)
      Storage.append_entry!(conv.id, "pi.compaction", %{"summary" => "s#{n}"}, head_entry_id: head)
    end

    {t_full, {read_full, derived_full}} = timed.(full_read)
    {t_pruned, {read_pruned, derived_pruned}} = timed.(pruned_read)

    if derived_full.messages != derived_pruned.messages do
      raise "derived messages differ at step #{n}"
    end

    {rf, tf} = acc.full
    {rp, tp} = acc.pruned
    %{acc | full: {rf + read_full, tf + t_full}, pruned: {rp + read_pruned, tp + t_pruned}, ids: ids}
  end)

report = fn label, {rows, micros} ->
  IO.puts(
    "#{label}: #{div(rows, steps)} entries read per step on average (#{rows} total), " <>
      "#{Float.round(micros / steps / 1000, 2)} ms per step"
  )
end

report.("full read   ", result.full)
report.("from marker ", result.pruned)
IO.puts("derived messages identical at every step: true")
