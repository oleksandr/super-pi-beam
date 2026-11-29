defmodule SuperPi.IdTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias SuperPi.Testing.Id, as: TestId

  test "the test configuration selects the seeded generator" do
    assert Application.fetch_env!(:super_pi, :id_generator) == SuperPi.Testing.Id
  end

  test "an uninstalled process gets real ids" do
    a = SuperPi.Id.uuid7()
    b = SuperPi.Id.uuid7()
    assert a != b
    assert Uniq.UUID.info!(a).version == 7
    assert SuperPi.Id.unique() != SuperPi.Id.unique()
  end

  describe "install/2" do
    test "gives a fixed transcript for a fixed seed" do
      TestId.install(42)
      first = for _ <- 1..3, do: SuperPi.Id.uuid7()

      TestId.install(42)
      assert first == for(_ <- 1..3, do: SuperPi.Id.uuid7())

      # Pinned literals catch an accidental change of the derivation.
      assert first == [
               "00000000-0001-7e79-aff0-156cc505a497",
               "00000000-0002-7acb-a314-73a51159de77",
               "00000000-0003-75bb-a7f2-ff98a13ad9af"
             ]

      assert SuperPi.Id.unique() == 417_368_000_000_001
    end

    test "different seeds give different values" do
      TestId.install(1)
      a = SuperPi.Id.uuid7()
      TestId.install(2)
      assert a != SuperPi.Id.uuid7()
    end

    test "uuid7 values are valid and sort in creation order" do
      TestId.install(5)
      ids = for _ <- 1..50, do: SuperPi.Id.uuid7()

      assert ids == Enum.sort(ids)
      assert ids == Enum.uniq(ids)

      for id <- ids do
        info = Uniq.UUID.info!(id)
        assert info.version == 7
        assert info.variant == <<2::2>>
      end
    end

    test "unique values are positive, increasing and seed-dependent" do
      TestId.install(5)
      xs = for _ <- 1..20, do: SuperPi.Id.unique()
      assert Enum.all?(xs, &(&1 > 0))
      assert xs == Enum.sort(Enum.uniq(xs))

      TestId.install(6)
      refute hd(xs) == SuperPi.Id.unique()
    end

    test "a Task shares the installing test's sequence" do
      TestId.install(9)
      expected = for _ <- 1..2, do: SuperPi.Id.uuid7()

      TestId.install(9)
      from_task = Task.async(fn -> SuperPi.Id.uuid7() end) |> Task.await()
      assert from_task == hd(expected)
      assert SuperPi.Id.uuid7() == List.last(expected)
    end

    test "concurrent tests stay isolated" do
      results =
        1..8
        |> Task.async_stream(
          fn i ->
            TestId.install({:iso, i})
            first = SuperPi.Id.uuid7()
            TestId.install({:iso, i})
            {first, SuperPi.Id.uuid7()}
          end,
          max_concurrency: 8
        )
        |> Enum.map(fn {:ok, r} -> r end)

      assert Enum.all?(results, fn {a, b} -> a == b end)
      assert results |> Enum.map(&elem(&1, 0)) |> Enum.uniq() |> length() == 8
    end

    test "an installation vanishes when its owner exits" do
      parent = self()

      {pid, mon} =
        spawn_monitor(fn ->
          TestId.install(3)
          send(parent, {:installed, SuperPi.Id.uuid7()})

          receive do
            :never -> :ok
          end
        end)

      assert_receive {:installed, _}
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^mon, :process, ^pid, :killed}

      # The keeper handles its mailbox in order, so a completed install proves it has already
      # processed the DOWN message of the dead owner.
      TestId.install(4)
      assert :ets.lookup(TestId, pid) == []
    end
  end

  property "the sequence depends only on the seed" do
    check all(seed <- term(), n <- integer(1..30), max_runs: 50) do
      TestId.install(seed)
      a = for _ <- 1..n, do: {SuperPi.Id.uuid7(), SuperPi.Id.unique()}
      TestId.install(seed)
      b = for _ <- 1..n, do: {SuperPi.Id.uuid7(), SuperPi.Id.unique()}
      assert a == b
    end
  end
end
