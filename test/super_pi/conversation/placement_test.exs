defmodule SuperPi.Conversation.PlacementTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias SuperPi.Conversation.Placement

  defp member(name, status \\ :alive), do: %{name: name, status: status}

  defp spec(conversation_id, extra \\ []),
    do: %{
      id: {:machine, conversation_id},
      start:
        {SuperPi.Conversation.Machine, :start_link, [[conversation_id: conversation_id] ++ extra]}
    }

  @members [
    %{name: :a@h, status: :alive},
    %{name: :b@h, status: :alive},
    %{name: :c@h, status: :alive}
  ]

  describe "choose_node/2" do
    test "returns an error when no member is alive" do
      assert {:error, :no_alive_nodes} = Placement.choose_node(spec(1), [])
      assert {:error, :no_alive_nodes} = Placement.choose_node(spec(1), [member(:a@h, :dead)])
    end

    test "never picks a member that is not alive" do
      members = [member(:a@h, :dead), member(:b@h), member(:c@h, :shutting_down)]
      assert {:ok, %{name: :b@h}} = Placement.choose_node(spec(7), members)
    end

    test "machine options do not change the choice for one conversation" do
      for id <- 1..50 do
        {:ok, plain} = Placement.choose_node(spec(id), @members)

        {:ok, with_opts} =
          Placement.choose_node(spec(id, llm_responder: :x, mode: "plan"), @members)

        assert plain == with_opts
      end
    end

    test "the choice does not depend on the order of the members" do
      for id <- 1..50 do
        {:ok, forward} = Placement.choose_node(spec(id), @members)
        {:ok, backward} = Placement.choose_node(spec(id), Enum.reverse(@members))
        assert forward == backward
      end
    end

    test "conversations spread over all members" do
      chosen =
        for id <- 1..200, into: MapSet.new() do
          {:ok, %{name: name}} = Placement.choose_node(spec(id), @members)
          name
        end

      assert chosen == MapSet.new([:a@h, :b@h, :c@h])
    end

    test "losing a member moves only the conversations that lived on it" do
      survivors = [member(:a@h), member(:b@h)]

      for id <- 1..200 do
        {:ok, before} = Placement.choose_node(spec(id), @members)
        {:ok, after_loss} = Placement.choose_node(spec(id), survivors)

        if before.name != :c@h do
          assert after_loss.name == before.name, "conversation #{id} moved without cause"
        end
      end
    end

    test "a spec without a conversation id is placed by its hash, without the id" do
      a = %{id: 1, start: {Mod, :start_link, [[]]}}
      b = %{id: 2, start: {Mod, :start_link, [[]]}}
      assert Placement.choose_node(a, @members) == Placement.choose_node(b, @members)

      assert {:ok, _} = Placement.choose_node(%{id: 3, start: {Mod, :start_link, []}}, @members)
    end

    property "always returns one of the alive members" do
      check all(
              id <- StreamData.integer(),
              names <-
                StreamData.list_of(StreamData.member_of([:a@h, :b@h, :c@h, :d@h]), min_length: 1),
              max_runs: 100
            ) do
        members = names |> Enum.uniq() |> Enum.map(&member/1)
        assert {:ok, chosen} = Placement.choose_node(spec(id), members)
        assert chosen in members
      end
    end
  end

  describe "has_quorum?/1" do
    test "is always true" do
      assert Placement.has_quorum?([])
      assert Placement.has_quorum?(@members)
    end
  end
end
