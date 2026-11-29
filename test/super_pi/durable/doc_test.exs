defmodule SuperPi.Durable.DocTest do
  use SuperPi.DataCase, async: false

  alias SuperPi.Durable.Doc
  alias SuperPi.Durable.Schemas.Document
  alias SuperPi.Durable.Schemas.DocumentRevision
  alias SuperPi.Durable.Storage

  describe "doc cache and rolled-back commits" do
    test "snapshot does not serve a value from a rolled-back commit" do
      conv = Storage.create_conversation!()
      assert Doc.snapshot("conversation", conv.id, "pi.live") == %{"status" => "idle"}

      assert_raise RuntimeError, "boom", fn ->
        Storage.commit(fn seq ->
          Doc.put_doc("conversation", conv.id, "pi.live", %{"status" => "phantom"}, seq)
          raise "boom"
        end)
      end

      assert Doc.snapshot("conversation", conv.id, "pi.live") == %{"status" => "idle"},
             "snapshot returned a value that was never persisted"
    end
  end

  # Runs `fun`; returns {:ok, value} or {:raised, exception}.
  defp attempt(fun) do
    {:ok, fun.()}
  rescue
    e -> {:raised, e}
  end

  describe "Doc.apply_ops and revision history" do
    @tag invariants: false
    test "apply_ops does not silently swallow a corrupt patch" do
      conv = Storage.create_conversation!()
      opts = [history_policy: "rewindable", checkpoint_every: 100]

      Storage.commit(fn seq ->
        Doc.put_doc("conversation", conv.id, "x.rewind", %{"a" => 1}, seq, opts)
      end)

      doc = Repo.one!(from(d in Document, where: d.scope_id == ^conv.id and d.kind == "x.rewind"))

      Repo.insert!(%DocumentRevision{
        document_id: doc.id,
        seq: Storage.current_seq() + 1,
        version: 1,
        is_checkpoint_base: false,
        ops: %{"ops" => [%{"op" => "replace", "path" => "/missing/deep", "value" => 2}]}
      })

      :ets.delete_all_objects(:super_pi_doc_cache)

      result = attempt(fn -> Doc.snapshot("conversation", conv.id, "x.rewind") end)

      refute result == {:ok, %{"a" => 1}},
             "corrupt patch ignored; stale base returned as if it were current"
    end

    test "latest-policy documents keep a bounded revision history" do
      conv = Storage.create_conversation!()

      for i <- 1..30 do
        Storage.commit(fn seq ->
          Doc.put_doc("conversation", conv.id, "pi.live", %{"status" => "s#{i}"}, seq)
        end)
      end

      doc = Repo.one!(from(d in Document, where: d.scope_id == ^conv.id and d.kind == "pi.live"))
      count = length(Repo.all(from(r in DocumentRevision, where: r.document_id == ^doc.id)))

      assert count <= 3, "latest doc accumulated #{count} revisions for 30 writes"
    end
  end
end
