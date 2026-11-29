defmodule SuperPi.Memory.Search.LikeTest do
  @moduledoc "The fallback backend of the note search, called directly."
  use SuperPi.DataCase, async: false

  alias SuperPi.Memory
  alias SuperPi.Memory.Search.Like

  @alice {"owner", "alice"}
  @bob {"owner", "bob"}

  defp write!(scope, title, body, topics \\ []) do
    {:ok, %{memory: m}} =
      Memory.write(scope, %{"title" => title, "body" => body, "topics" => topics})

    m
  end

  defp ranked(scope, words, topic \\ nil, limit \\ 10) do
    {:ok, rows} = Like.candidates(scope, words, topic, limit)
    rows
  end

  test "names itself for the details of a result" do
    assert Like.name() == "like"
  end

  test "matches a word anywhere in the title, topics or body" do
    t = write!(@alice, "Kubernetes", "x")
    b = write!(@alice, "Runbook", "restart kubernetes")
    p = write!(@alice, "Other", "y", ["kubernetes"])
    write!(@alice, "Coffee", "espresso")

    assert @alice |> ranked(["kubernetes"]) |> Enum.map(&elem(&1, 0)) |> Enum.sort() ==
             Enum.sort([t.id, b.id, p.id])
  end

  test "weights the title 3, the topics 2 and the body 1" do
    title = write!(@alice, "kubernetes", "x")
    topics = write!(@alice, "Two", "x", ["kubernetes"])
    body = write!(@alice, "Three", "kubernetes")

    assert [{title.id, 3.0}, {topics.id, 2.0}, {body.id, 1.0}] == ranked(@alice, ["kubernetes"])
  end

  test "adds the weights of every word that hits" do
    both = write!(@alice, "alpha", "beta")
    one = write!(@alice, "alpha", "nothing")

    assert [{both.id, 4.0}, {one.id, 3.0}] == ranked(@alice, ["alpha", "beta"])
  end

  test "matches substrings, unlike the indexed backends" do
    m = write!(@alice, "Catalog", "x")
    assert [{m.id, 3.0}] == ranked(@alice, ["log"])
  end

  test "ignores case" do
    m = write!(@alice, "KUBERNETES", "x")
    assert [{m.id, 3.0}] == ranked(@alice, ["kubernetes"])
  end

  test "with no words, lists the scope with a flat rank" do
    a = write!(@alice, "One", "x")
    b = write!(@alice, "Two", "y")
    write!(@bob, "Three", "z")

    assert @alice |> ranked([]) |> Enum.map(&elem(&1, 0)) |> Enum.sort() ==
             Enum.sort([a.id, b.id])

    assert Enum.all?(ranked(@alice, []), fn {_, rank} -> rank == 1.0 end)
  end

  test "stays inside the scope" do
    mine = write!(@alice, "Shared", "x")
    write!(@bob, "Shared", "x")
    assert [{mine.id, 3.0}] == ranked(@alice, ["shared"])
  end

  test "filters by topic and lists by topic alone" do
    office = write!(@alice, "Coffee", "x", ["office"])
    write!(@alice, "Upgrade", "x", ["ops"])

    assert [{office.id, 1.0}] == ranked(@alice, [], "office")
    assert [{office.id, 3.0}] == ranked(@alice, ["coffee"], "office")
  end

  test "treats % and _ in a word as plain characters" do
    write!(@alice, "Plain", "text")
    assert [] == ranked(@alice, ["%"])
    assert [] == ranked(@alice, ["_"])
  end

  test "honours the limit" do
    for n <- 1..5, do: write!(@alice, "Note #{n}", "common")
    assert length(ranked(@alice, ["common"], nil, 3)) == 3
  end
end
