defmodule SuperPi.ClockTest do
  use ExUnit.Case, async: true

  alias SuperPi.Clock
  alias SuperPi.Testing.Clock, as: Virtual

  @start ~U[2026-03-08 06:59:30.500000Z]

  describe "SuperPi.Clock.System" do
    test "reads the real clock" do
      assert %DateTime{} = SuperPi.Clock.System.utc_now()

      assert abs(
               SuperPi.Clock.System.system_ms() -
                 DateTime.to_unix(DateTime.utc_now(), :millisecond)
             ) < 5_000

      first = SuperPi.Clock.System.monotonic_ms()
      assert SuperPi.Clock.System.monotonic_ms() >= first
    end

    test "send_after delivers the message" do
      SuperPi.Clock.System.send_after(self(), :real_tick, 1)
      assert_receive :real_tick, 1_000
    end
  end

  describe "dispatch" do
    test "the test configuration selects the virtual clock" do
      assert Application.get_env(:super_pi, :clock) == SuperPi.Testing.Clock
    end

    test "a test without a virtual clock reads the real clock" do
      assert abs(Clock.system_ms() - DateTime.to_unix(DateTime.utc_now(), :millisecond)) < 5_000
      assert_raise ArgumentError, ~r/no virtual clock/, fn -> Virtual.advance(1) end
    end
  end

  describe "virtual clock" do
    setup do
      {:ok, clock} = Virtual.start(utc: @start)
      %{clock: clock}
    end

    test "time stands still until advance/1" do
      assert Clock.utc_now() == @start
      assert Clock.utc_now() == @start
      assert Clock.monotonic_ms() == 0
      assert Clock.system_ms() == DateTime.to_unix(@start, :millisecond)
    end

    test "advance/1 moves every reading by the same amount" do
      :ok = Virtual.advance(90_000)

      assert Clock.utc_now() == DateTime.add(@start, 90, :second)
      assert Clock.monotonic_ms() == 90_000
      assert Clock.system_ms() == DateTime.to_unix(@start, :millisecond) + 90_000
      assert Clock.system_seconds() == div(Clock.system_ms(), 1_000)

      assert Clock.monotonic_native() ==
               System.convert_time_unit(90_000, :millisecond, :native)
    end

    test "set_utc/1 moves the wall time and leaves monotonic time and timers alone" do
      Clock.send_after(self(), :tick, 1_000)
      :ok = Virtual.set_utc(~U[2030-01-01 00:00:00Z])

      assert Clock.utc_now() == ~U[2030-01-01 00:00:00.000000Z]
      assert Clock.monotonic_ms() == 0
      refute_received :tick
      assert Virtual.pending_timers() == 1
    end

    test "send_after/3 fires only when virtual time passes the deadline" do
      Clock.send_after(self(), :late, 5_000)
      Clock.send_after(self(), :early, 1_000)
      assert Virtual.pending_timers() == 2

      Virtual.advance(999)
      refute_received :early

      Virtual.advance(1)
      assert_received :early
      refute_received :late

      Virtual.advance(4_000)
      assert_received :late
      assert Virtual.pending_timers() == 0
    end

    test "one advance fires the due timers in deadline order" do
      Clock.send_after(self(), :third, 300)
      Clock.send_after(self(), :first, 100)
      Clock.send_after(self(), :second, 200)

      Virtual.advance(1_000)

      assert {:messages, [:first, :second, :third]} = Process.info(self(), :messages)
    end

    test "a timer for an exited process is dropped" do
      dead = spawn(fn -> :ok end)
      ref = Process.monitor(dead)
      assert_receive {:DOWN, ^ref, :process, ^dead, _}

      Clock.send_after(dead, :lost, 10)
      assert :ok = Virtual.advance(10)
    end

    test "a zero delay sends at once" do
      Clock.send_after(self(), :now, 0)
      assert_received :now
    end

    test "a Task reads the clock of the test that started it" do
      assert Task.async(fn -> Clock.utc_now() end) |> Task.await() == @start

      Virtual.advance(1_000)
      assert Task.async(fn -> Clock.monotonic_ms() end) |> Task.await() == 1_000
    end

    test "a linked child reads the clock of its ancestor" do
      {:ok, agent} = Agent.start_link(fn -> :ok end)
      assert Agent.get(agent, fn _ -> Clock.utc_now() end) == @start
    end

    test "an unrelated process reads the real clock until allowed", %{clock: clock} do
      read = fn -> Clock.monotonic_ms() end
      Virtual.advance(42_000)

      outsider = spawn_reader(read)
      refute call_reader(outsider) == 42_000

      Virtual.allow(outsider)
      assert call_reader(outsider) == 42_000
      assert Process.alive?(clock)
    end
  end

  describe "isolation" do
    test "two tests keep separate time" do
      run = fn start, advance ->
        Task.async(fn ->
          {:ok, _} = Virtual.start(utc: start)
          Virtual.advance(advance)
          Clock.utc_now()
        end)
      end

      a = run.(~U[2026-01-01 00:00:00Z], 1_000)
      b = run.(~U[2027-01-01 00:00:00Z], 2_000)

      assert Task.await(a) == ~U[2026-01-01 00:00:01.000000Z]
      assert Task.await(b) == ~U[2027-01-01 00:00:02.000000Z]
    end

    test "the clock stops with its owner" do
      parent = self()

      {:ok, owner} =
        Task.start(fn ->
          {:ok, clock} = Virtual.start()
          send(parent, {:clock, clock})
          receive do: (:stop -> :ok)
        end)

      assert_receive {:clock, clock}
      ref = Process.monitor(clock)
      send(owner, :stop)
      assert_receive {:DOWN, ^ref, :process, ^clock, :normal}
    end
  end

  defp spawn_reader(read) do
    spawn_link(fn -> reader_loop(read) end)
  end

  defp reader_loop(read) do
    receive do
      {:read, from} ->
        send(from, {:value, read.()})
        reader_loop(read)
    end
  end

  defp call_reader(pid) do
    send(pid, {:read, self()})
    assert_receive {:value, value}
    value
  end
end
