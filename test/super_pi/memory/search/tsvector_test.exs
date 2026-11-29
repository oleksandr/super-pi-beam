defmodule SuperPi.Memory.Search.TsvectorTest do
  @moduledoc """
  The PostgreSQL backend of the note search, called directly. The `search` column exists only
  there, so the database tests run with `make test-postgres`.
  """
  use SuperPi.DataCase, async: false

  alias SuperPi.Memory
  alias SuperPi.Memory.Search.Tsvector

  @alice {"owner", "alice"}
  @bob {"owner", "bob"}

  defp write!(scope, title, body, topics \\ []) do
    {:ok, %{memory: m}} =
      Memory.write(scope, %{"title" => title, "body" => body, "topics" => topics})

    m
  end

  defp ids(scope, words, topic \\ nil, limit \\ 10) do
    {:ok, rows} = Tsvector.candidates(scope, words, topic, limit)
    Enum.map(rows, &elem(&1, 0))
  end

  test "names itself for the details of a result" do
    assert Tsvector.name() == "tsvector"
  end

  describe "against PostgreSQL" do
    @describetag :postgres

    test "finds a note by a word of its title, body or topics" do
      t = write!(@alice, "Kubernetes upgrade", "plan")
      b = write!(@alice, "Runbook", "restart the kubernetes control plane")
      p = write!(@alice, "Other", "text", ["kubernetes"])
      write!(@alice, "Coffee", "espresso")

      assert Enum.sort(ids(@alice, ["kubernetes"])) == Enum.sort([t.id, b.id, p.id])
    end

    test "ranks a title hit above a body hit" do
      body = write!(@alice, "Runbook", "all about kubernetes")
      title = write!(@alice, "Kubernetes", "all about something else")
      assert ids(@alice, ["kubernetes"]) == [title.id, body.id]
    end

    test "any word matches, and the word or is dropped" do
      a = write!(@alice, "Alpha note", "one")
      b = write!(@alice, "Beta note", "two")
      write!(@alice, "Gamma note", "three")

      assert Enum.sort(ids(@alice, ["alpha", "or", "beta"])) == Enum.sort([a.id, b.id])
    end

    test "does not stem and does not fold accents" do
      write!(@alice, "Deploy", "x")
      write!(@alice, "Café", "x")

      assert ids(@alice, ["deploys"]) == []
      assert ids(@alice, ["cafe"]) == []
    end

    test "stays inside the scope and filters by topic" do
      mine = write!(@alice, "Shared words", "text", ["office"])
      write!(@alice, "Shared words too", "text", ["ops"])
      write!(@bob, "Shared words", "text")

      assert ids(@alice, ["shared"], "office") == [mine.id]
    end

    test "honours the limit" do
      for n <- 1..5, do: write!(@alice, "Note #{n}", "common word")
      assert length(ids(@alice, ["common"], nil, 3)) == 3
    end

    test "does not raise on punctuation that the query parser reads as syntax" do
      assert {:ok, _} = Tsvector.candidates(@alice, ["a'b", "\"", "&", "!"], nil, 5)
    end
  end
end
