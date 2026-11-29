defmodule SuperPi.Durable.Schemas.MemoryTest do
  @moduledoc "Changesets and constraints of the `memories` and `memory_links` schemas."
  use SuperPi.DataCase, async: false

  alias SuperPi.Durable.Schemas.{Memory, MemoryLink}

  defp valid_note(extra \\ %{}) do
    Map.merge(
      %{
        slug: "deploy-runbook",
        title: "Deploy runbook",
        body: "Run make release.",
        created_seq: 1,
        updated_seq: 1
      },
      extra
    )
  end

  describe "Memory.changeset/2" do
    test "accepts the required fields and applies the defaults" do
      cs = Memory.changeset(%Memory{}, valid_note())
      assert cs.valid?

      note = Ecto.Changeset.apply_changes(cs)
      assert note.scope_kind == "owner"
      assert note.scope_id == ""
      assert note.topics == ""
      assert note.provenance == "agent"
      assert note.confidence == 0.7
      assert note.source == %{}
      refute note.pinned
    end

    test "requires slug, title, body and both seqs" do
      for field <- [:slug, :title, :body, :created_seq, :updated_seq] do
        cs = Memory.changeset(%Memory{}, Map.delete(valid_note(), field))
        refute cs.valid?, "#{field} must be required"
        assert Keyword.has_key?(cs.errors, field)
      end
    end

    test "keeps confidence between 0 and 1" do
      assert Memory.changeset(%Memory{}, valid_note(%{confidence: 0.0})).valid?
      assert Memory.changeset(%Memory{}, valid_note(%{confidence: 1.0})).valid?

      for bad <- [-0.1, 1.1] do
        cs = Memory.changeset(%Memory{}, valid_note(%{confidence: bad}))
        refute cs.valid?
        assert Keyword.has_key?(cs.errors, :confidence)
      end
    end

    test "ignores fields that are not castable" do
      cs =
        Memory.changeset(%Memory{}, valid_note(%{id: 99, inserted_at: ~U[2020-01-01 00:00:00Z]}))

      refute Map.has_key?(cs.changes, :id)
      refute Map.has_key?(cs.changes, :inserted_at)
    end

    test "a second note with the same scope and slug fails on the unique index" do
      Repo.insert!(Memory.changeset(%Memory{}, valid_note()))

      assert {:error, cs} = Repo.insert(Memory.changeset(%Memory{}, valid_note()))
      assert {"has already been taken", _} = cs.errors[:scope_kind]
    end

    test "the same slug is allowed in another scope" do
      Repo.insert!(Memory.changeset(%Memory{}, valid_note()))

      assert {:ok, _} =
               Repo.insert(Memory.changeset(%Memory{}, valid_note(%{scope_id: "alice"})))

      assert {:ok, _} =
               Repo.insert(Memory.changeset(%Memory{}, valid_note(%{scope_kind: "global"})))
    end
  end

  describe "MemoryLink.changeset/2" do
    @link %{from_id: 1, to_id: 2, rel: "related", created_seq: 5}

    defp insert_notes do
      a = Repo.insert!(Memory.changeset(%Memory{}, valid_note(%{slug: "a"})))
      b = Repo.insert!(Memory.changeset(%Memory{}, valid_note(%{slug: "b"})))
      {a, b}
    end

    test "accepts a complete edge" do
      cs = MemoryLink.changeset(%MemoryLink{}, @link)
      assert cs.valid?
    end

    test "requires every field" do
      for field <- Map.keys(@link) do
        cs = MemoryLink.changeset(%MemoryLink{}, Map.delete(@link, field))
        refute cs.valid?, "#{field} must be required"
        assert Keyword.has_key?(cs.errors, field)
      end
    end

    test "stores the edge and stamps only inserted_at" do
      {a, b} = insert_notes()
      attrs = %{@link | from_id: a.id, to_id: b.id}
      link = Repo.insert!(MemoryLink.changeset(%MemoryLink{}, attrs))
      assert %DateTime{} = link.inserted_at
      refute Map.has_key?(link, :updated_at)
      assert Repo.get!(MemoryLink, link.id).rel == "related"
    end
  end
end
