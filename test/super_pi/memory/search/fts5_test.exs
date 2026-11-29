defmodule SuperPi.Memory.Search.FTS5Test do
  @moduledoc "The SQLite backend of the note search, called directly."
  use SuperPi.DataCase, async: false

  alias SuperPi.Memory
  alias SuperPi.Memory.Search.FTS5

  # The FTS5 table exists only on SQLite.
  @moduletag skip: Application.compile_env(:super_pi, :storage_backend, :sqlite) != :sqlite

  @alice {"owner", "alice"}
  @bob {"owner", "bob"}

  defp write!(scope, title, body, topics \\ []) do
    {:ok, %{memory: m}} =
      Memory.write(scope, %{"title" => title, "body" => body, "topics" => topics})

    m
  end

  defp ids(result), do: result |> elem(1) |> Enum.map(&elem(&1, 0))

  test "names itself for the details of a result" do
    assert FTS5.name() == "fts5"
  end

  test "finds a note by a word of its title, body or topics" do
    by_title = write!(@alice, "Kubernetes upgrade", "plan")
    by_body = write!(@alice, "Runbook", "restart the kubernetes control plane")
    by_topic = write!(@alice, "Other", "text", ["kubernetes"])
    _unrelated = write!(@alice, "Coffee", "espresso")

    result = FTS5.candidates(@alice, ["kubernetes"], nil, 10)
    assert {:ok, rows} = result
    assert Enum.sort(ids(result)) == Enum.sort([by_title.id, by_body.id, by_topic.id])
    assert Enum.all?(rows, fn {_id, rank} -> is_float(rank) end)
  end

  test "ranks a title hit above a body hit" do
    body = write!(@alice, "Runbook", "all about kubernetes")
    title = write!(@alice, "Kubernetes", "all about something else")

    assert [first, second] = ids(FTS5.candidates(@alice, ["kubernetes"], nil, 10))
    assert {first, second} == {title.id, body.id}
  end

  test "any word matches" do
    a = write!(@alice, "Alpha note", "one")
    b = write!(@alice, "Beta note", "two")
    write!(@alice, "Gamma note", "three")

    assert Enum.sort(ids(FTS5.candidates(@alice, ["alpha", "beta"], nil, 10))) ==
             Enum.sort([a.id, b.id])
  end

  test "stays inside the scope" do
    mine = write!(@alice, "Shared words", "text")
    write!(@bob, "Shared words", "text")

    assert ids(FTS5.candidates(@alice, ["shared"], nil, 10)) == [mine.id]
  end

  test "filters by topic" do
    office = write!(@alice, "Coffee order", "kubernetes cluster", ["office"])
    write!(@alice, "Upgrade", "kubernetes cluster", ["ops"])

    assert ids(FTS5.candidates(@alice, ["kubernetes"], "office", 10)) == [office.id]
  end

  test "honours the limit" do
    for n <- 1..5, do: write!(@alice, "Note #{n}", "common word")
    assert length(ids(FTS5.candidates(@alice, ["common"], nil, 3))) == 3
  end

  test "returns no rows when nothing matches" do
    write!(@alice, "Coffee", "espresso")
    assert {:ok, []} = FTS5.candidates(@alice, ["kubernetes"], nil, 10)
  end

  test "takes words from Search.query_words, so query syntax never reaches MATCH" do
    write!(@alice, "Plain", "text")
    words = SuperPi.Memory.Search.query_words(~s[kubernetes" AND (NOT * OR ^ ' --])
    assert {:ok, []} = FTS5.candidates(@alice, words, nil, 10)
  end
end
