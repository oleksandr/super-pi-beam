defmodule SuperPi.Conversation.RegistryWatch do
  @moduledoc """
  Lets a caller wait for a change of `SuperPi.ConversationRegistry` without polling.

  `Horde.Registry` updates its lookup table asynchronously: a name that was just registered is not
  visible for a moment, and the name of a process that just exited stays until the registry handles
  the exit. This process is a registry listener. The registry sends it a message after each change
  of its lookup table, so a waiter wakes up when the change is visible and needs no sleep loop.

  The wait runs in the calling process. The machine supervisor never waits (see
  `SuperPi.Conversation.Machine.start_link/1`).

  The registry sends to its listeners with `send/2`, which raises when the process is not
  registered. This process therefore starts before the registry and must not crash. It does no I/O
  and keeps only a map of waiters.
  """

  use GenServer
  require Logger

  @default_timeout_ms 5_000
  @waiters_max 10_000

  @doc false
  def child_spec(opts) do
    %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}, type: :worker}
  end

  @doc false
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc """
  Waits until `pid` is registered under `key` (`Locator.key/1`), as `Locator.whereis/1` sees it.
  Returns `:ok`, or `:timeout`. The key, not the conversation id, keeps this module free of a
  dependency on `Locator`.
  """
  @spec await_registered(term(), pid(), keyword()) :: :ok | :timeout
  def await_registered(key, pid, opts \\ []) do
    call({:await, :registered, key, pid}, opts)
  end

  @doc """
  Waits until nothing is registered under `key`, as `Locator.whereis/1` sees it. Returns `:ok`, or
  `:timeout`.
  """
  @spec await_gone(term(), keyword()) :: :ok | :timeout
  def await_gone(key, opts \\ []) do
    call({:await, :gone, key, nil}, opts)
  end

  defp call(message, opts) do
    server = Keyword.get(opts, :server, __MODULE__)
    timeout = Keyword.get(opts, :timeout, @default_timeout_ms)
    # The server answers `:timeout` itself. The call deadline is a margin for a dead server.
    GenServer.call(
      server,
      Tuple.insert_at(message, tuple_size(message), timeout),
      timeout + 1_000
    )
  catch
    :exit, _ -> :timeout
  end

  # --- Server ---

  @impl GenServer
  def init(opts) do
    {:ok, %{waiters: %{}, registry: Keyword.get(opts, :registry, SuperPi.ConversationRegistry)}}
  end

  @impl GenServer
  def handle_call({:await, kind, key, pid, timeout}, from, state) do
    cond do
      satisfied?(kind, state.registry, key, pid, nil) ->
        {:reply, :ok, state}

      map_size(state.waiters) >= @waiters_max ->
        {:reply, :timeout, state}

      true ->
        ref = make_ref()
        timer_ref = SuperPi.Clock.send_after(self(), {:expire, ref}, timeout)
        waiter = %{from: from, kind: kind, key: key, pid: pid, timer_ref: timer_ref}
        {:noreply, %{state | waiters: Map.put(state.waiters, ref, waiter)}}
    end
  end

  @impl GenServer
  def handle_info({:expire, ref}, state) do
    case Map.pop(state.waiters, ref) do
      {nil, _} ->
        {:noreply, state}

      {%{from: from}, waiters} ->
        GenServer.reply(from, :timeout)
        {:noreply, %{state | waiters: waiters}}
    end
  end

  # The registry sends these after it changed its lookup table, so a check here sees the change.
  def handle_info({:register, _registry, key, _pid, _value}, state),
    do: {:noreply, wake(state, key, nil)}

  # For some changes the registry sends this before it deletes the row. The row of `pid` counts as
  # gone, or the waiter would see it still there.
  def handle_info({:unregister, _registry, key, pid}, state),
    do: {:noreply, wake(state, key, pid)}

  def handle_info(other, state) do
    Logger.debug("[RegistryWatch] ignoring unexpected message: #{inspect(other)}")
    {:noreply, state}
  end

  defp wake(%{waiters: waiters} = state, _key, _gone) when map_size(waiters) == 0, do: state

  defp wake(state, key, gone) do
    {done, waiting} =
      Enum.split_with(state.waiters, fn {_ref, w} ->
        w.key == key and satisfied?(w.kind, state.registry, key, w.pid, gone)
      end)

    Enum.each(done, fn {_ref, %{from: from, timer_ref: timer_ref}} ->
      if timer_ref, do: Process.cancel_timer(timer_ref)
      GenServer.reply(from, :ok)
    end)

    %{state | waiters: Map.new(waiting)}
  end

  defp satisfied?(:registered, registry, key, pid, _gone),
    do: match?([{^pid, _}], Horde.Registry.lookup(registry, key))

  defp satisfied?(:gone, registry, key, _pid, gone) do
    case Horde.Registry.lookup(registry, key) do
      [] -> true
      [{pid, _}] -> pid == gone
    end
  end
end
