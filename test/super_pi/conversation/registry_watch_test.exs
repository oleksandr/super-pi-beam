defmodule SuperPi.Conversation.RegistryWatchTest do
  @moduledoc """
  The registry race of R8 (T29). `Horde.Registry` shows a change in its lookup table a moment after
  the change. Waiters wake on a message from the registry, and no library code sleeps.
  """
  use SuperPi.DataCase, async: false

  alias SuperPi.Conversation.{Locator, Machine, RegistryWatch}

  @files ~w(lib/super_pi/conversation/machine.ex lib/super_pi/conversation/locator.ex
            lib/super_pi/conversation/registry_watch.ex)

  # A process that only exists, registered under a fake conversation id.
  defp idle_process do
    spawn(fn ->
      receive do
        :stop -> :ok
      end
    end)
  end

  defp register(id, pid),
    do: :yes = Horde.Registry.register_name({Locator.registry(), Locator.key(id)}, pid)

  defp async_wait(fun), do: Task.async(fun)

  defp pending?(task), do: Task.yield(task, 30) == nil

  test "await_registered waits until the registry shows the name" do
    id = "rw-#{System.unique_integer([:positive])}"
    pid = idle_process()
    task = async_wait(fn -> RegistryWatch.await_registered(Locator.key(id), pid) end)

    assert pending?(task)
    register(id, pid)
    assert {:ok, :ok} = Task.yield(task, 5_000)
    assert Locator.whereis(id) == pid
  end

  test "await_registered returns :timeout when the name never appears" do
    pid = idle_process()
    assert RegistryWatch.await_registered(Locator.key("rw-never"), pid, timeout: 20) == :timeout
  end

  test "await_gone waits for the exit of the registered process" do
    id = "rw-#{System.unique_integer([:positive])}"
    pid = idle_process()
    register(id, pid)
    assert {:ok, ^pid} = {:ok, Locator.whereis(id)}

    task = async_wait(fn -> Locator.await_gone(id) end)
    assert pending?(task)
    send(pid, :stop)
    assert {:ok, :ok} = Task.yield(task, 5_000)
    assert Locator.whereis(id) == nil
  end

  test "await_gone returns at once when nothing is registered" do
    assert Locator.await_gone("rw-nobody") == :ok
  end

  test "await_gone returns :timeout while the process lives" do
    id = "rw-#{System.unique_integer([:positive])}"
    pid = idle_process()
    register(id, pid)
    assert Locator.await_gone(id, 20) == :timeout
    send(pid, :stop)
  end

  test "an unregister message counts as gone even before the row is deleted" do
    # For some changes the registry sends the message before it deletes the row (`unregister_local/3`).
    id = "rw-#{System.unique_integer([:positive])}"
    pid = idle_process()
    register(id, pid)
    task = async_wait(fn -> Locator.await_gone(id) end)
    assert pending?(task)

    send(RegistryWatch, {:unregister, Locator.registry(), Locator.key(id), pid})
    assert {:ok, :ok} = Task.yield(task, 5_000)
    send(pid, :stop)
  end

  test "an unregister message of another process does not release a waiter" do
    id = "rw-#{System.unique_integer([:positive])}"
    pid = idle_process()
    register(id, pid)
    task = async_wait(fn -> Locator.await_gone(id) end)
    assert pending?(task)

    send(RegistryWatch, {:unregister, Locator.registry(), Locator.key(id), idle_process()})
    assert pending?(task)
    send(pid, :stop)
    assert {:ok, :ok} = Task.yield(task, 5_000)
  end

  test "a machine is visible to whereis/1 when start_link returns" do
    for n <- 1..25 do
      conv = SuperPi.Durable.Storage.create_conversation!()
      {:ok, pid} = Machine.start_link(conversation_id: conv.id, extensions: [])
      assert Locator.whereis(conv.id) == pid, "run #{n}"
      Process.unlink(pid)
      :gen_statem.stop(pid)
      assert Locator.await_gone(conv.id) == :ok
    end
  end

  test "a conversation restarts again and again, as the Horde supervisor does after a crash" do
    conv = SuperPi.Durable.Storage.create_conversation!()

    for n <- 1..40 do
      {:ok, pid} = Locator.ensure_started(conv.id, [extensions: []], restart: :temporary)
      assert Locator.whereis(conv.id) == pid, "run #{n}"
      ref = Process.monitor(pid)
      # Wait for recovery to end first. A kill in the middle of a database call would break the
      # shared sandbox connection, which a node failure does not do.
      assert {:idle, _} = :gen_statem.call(pid, :get_state)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 5_000
      assert Locator.await_gone(conv.id) == :ok
    end
  end

  test "no library file of the machine start path sleeps" do
    sleeps =
      for file <- @files,
          {line, n} <- file |> File.stream!() |> Enum.with_index(1),
          not String.starts_with?(String.trim_leading(line), "#"),
          String.contains?(line, "Process." <> "sleep"),
          do: "#{file}:#{n}"

    assert sleeps == []
  end
end
