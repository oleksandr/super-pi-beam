# Compiled only for tests, or when the host app sets `config :super_pi, :testing, true`.
if Mix.env() == :test or Application.compile_env(:super_pi, :testing, false) do
  defmodule SuperPi.Testing.Wait do
    @moduledoc """
    Waits for tests: poll a condition, or receive an event, instead of sleeping for a fixed time.

    A fixed sleep is too short on a slow machine and wastes time on a fast one. Every helper here
    returns as soon as its condition holds and fails with a clear message at a deadline.

    Options shared by the helpers:

      * `:timeout` - the deadline in milliseconds (default 5000)
      * `:interval` - the pause between two polls in milliseconds (default 10)
      * `:message` - text that names what the test waited for, shown on failure
    """

    alias SuperPi.Conversation.Machine

    @default_timeout 5_000
    @default_interval 10

    @type opts :: [timeout: pos_integer(), interval: pos_integer(), message: String.t()]

    @doc """
    Calls `fun` until it returns a truthy value, and returns that value.

    A raise or an exit inside `fun` counts as "not yet", so a poll can call a process that is
    still starting. At the deadline the call fails and shows the last value, or the last error, of
    `fun`.
    """
    @spec eventually((-> term()), opts()) :: term()
    def eventually(fun, opts \\ []) when is_function(fun, 0) do
      timeout = Keyword.get(opts, :timeout, @default_timeout)
      interval = Keyword.get(opts, :interval, @default_interval)
      deadline = monotonic_ms() + timeout
      poll(fun, deadline, interval, opts, :never_ran)
    end

    defp poll(fun, deadline, interval, opts, _last) do
      result =
        try do
          {:ok, fun.()}
        rescue
          error -> {:error, error}
        catch
          :exit, reason -> {:error, {:exit, reason}}
        end

      case result do
        {:ok, value} when value not in [nil, false] ->
          value

        other ->
          if monotonic_ms() >= deadline do
            fail(opts, other)
          else
            # The one place where the test suite polls with a pause. Everything else waits for an
            # event or a state.
            Process.sleep(interval)
            poll(fun, deadline, interval, opts, other)
          end
      end
    end

    @spec fail(keyword(), {:ok, term()} | {:error, term()}) :: no_return()
    defp fail(opts, {:ok, value}) do
      ExUnit.Assertions.flunk(
        "timed out after #{Keyword.get(opts, :timeout, @default_timeout)} ms waiting for " <>
          "#{Keyword.get(opts, :message, "the condition")}; last value: #{inspect(value)}"
      )
    end

    defp fail(opts, {:error, error}) do
      ExUnit.Assertions.flunk(
        "timed out after #{Keyword.get(opts, :timeout, @default_timeout)} ms waiting for " <>
          "#{Keyword.get(opts, :message, "the condition")}; last error: #{inspect(error)}"
      )
    end

    @doc """
    Checks that `fun` stays truthy for a whole window (default 200 ms) and returns `:ok`.

    Use it only for a "nothing happens" assertion that has no event to wait for, for example "the
    machine is not restarted". It cannot prove the negative, it gives the system a fixed time to
    do the wrong thing. Prefer `eventually/2`, `await_event/2` or `await_state/3` when the test can
    wait for the right thing instead. Option `:window` sets the length in milliseconds.
    """
    @spec stays((-> term()), keyword()) :: :ok
    def stays(fun, opts \\ []) when is_function(fun, 0) do
      window = Keyword.get(opts, :window, 200)
      interval = Keyword.get(opts, :interval, @default_interval)
      deadline = monotonic_ms() + window
      watch(fun, deadline, interval, opts)
    end

    defp watch(fun, deadline, interval, opts) do
      value = fun.()

      cond do
        value in [nil, false] ->
          ExUnit.Assertions.flunk(
            "#{Keyword.get(opts, :message, "the condition")} did not hold for the whole window; " <>
              "value: #{inspect(value)}"
          )

        monotonic_ms() >= deadline ->
          :ok

        true ->
          Process.sleep(interval)
          watch(fun, deadline, interval, opts)
      end
    end

    @doc """
    Subscribes the test process to the events of one conversation (PubSub topic `"conversation:<id>"`).

    Call it before the action that publishes the event, so `await_event/2` cannot miss it.
    """
    @spec subscribe(integer()) :: :ok
    def subscribe(conversation_id) do
      Phoenix.PubSub.subscribe(SuperPi.PubSub, "conversation:#{conversation_id}")
    end

    @doc """
    Forwards a telemetry event to the test process as `{:telemetry, event, measurements, metadata}`.

    The handler is detached when the test ends. Call it before the action that emits the event.
    """
    @spec attach_telemetry([atom()]) :: :ok
    def attach_telemetry(event) when is_list(event) do
      id = {__MODULE__, event, make_ref()}
      test = self()

      :ok =
        :telemetry.attach(
          id,
          event,
          fn name, measurements, metadata, _ ->
            send(test, {:telemetry, name, measurements, metadata})
          end,
          nil
        )

      ExUnit.Callbacks.on_exit(fn -> :telemetry.detach(id) end)
    end

    @doc """
    Waits for one event and returns it.

      * `{:conversation, conversation_id, type}` - a `SuperPi.Event` of type `type` (a string such
        as `"turn_completed"`). Returns the wire map. Needs `subscribe/1` first.
      * `{:telemetry, event_name}` - returns `{measurements, metadata}`. Needs `attach_telemetry/1`
        first.

    Messages that do not match stay in the mailbox.
    """
    @spec await_event(
            {:conversation, integer(), String.t()} | {:telemetry, [atom()]},
            opts()
          ) :: map() | {map(), map()}
    def await_event(spec, opts \\ [])

    def await_event({:conversation, conversation_id, type}, opts) do
      timeout = Keyword.get(opts, :timeout, @default_timeout)

      receive do
        {:conversation_event, ^conversation_id, %{"type" => ^type} = wire} -> wire
      after
        timeout ->
          ExUnit.Assertions.flunk(
            "timed out after #{timeout} ms waiting for a #{type} event of conversation " <>
              "#{conversation_id}"
          )
      end
    end

    def await_event({:telemetry, event}, opts) do
      timeout = Keyword.get(opts, :timeout, @default_timeout)

      receive do
        {:telemetry, ^event, measurements, metadata} -> {measurements, metadata}
      after
        timeout ->
          ExUnit.Assertions.flunk(
            "timed out after #{timeout} ms waiting for the telemetry event #{inspect(event)}"
          )
      end
    end

    @doc """
    Waits until the conversation machine `pid` is in `state` and returns the machine data.

    `await_state(pid, :idle)` is the usual "the turn is over" wait. Pass `:data` (a function from
    the machine data to a boolean) to wait for a data condition too, for example
    `data: fn data -> data.steer_messages != [] end`. The `opts/0` options apply as well.
    """
    @spec await_state(GenServer.server(), atom(), keyword()) :: map()
    def await_state(pid, state, opts \\ []) when is_atom(state) do
      data_ok? = Keyword.get(opts, :data, fn _ -> true end)
      message = Keyword.get(opts, :message, "the machine to reach #{inspect(state)}")

      eventually(
        fn ->
          case Machine.get_state(pid) do
            {^state, data} -> data_ok?.(data) && data
            _ -> false
          end
        end,
        Keyword.put(opts, :message, message)
      )
    end

    @doc """
    Waits until the process `pid` is dead.
    """
    @spec await_down(pid(), timeout()) :: :ok
    def await_down(pid, timeout \\ @default_timeout) when is_pid(pid) do
      ref = Process.monitor(pid)

      receive do
        {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
      after
        timeout ->
          ExUnit.Assertions.flunk("process #{inspect(pid)} is still alive after #{timeout} ms")
      end
    end

    @doc """
    Blocks the calling process until the test kills it.

    Use it in a fake that simulates a hang (a slow tool, a stuck LLM). To let the fake finish
    instead, `receive` a release message from the test.
    """
    @spec hang() :: no_return()
    def hang do
      receive do
        :__wait_never_sent__ -> hang()
      end
    end

    @doc """
    Blocks until the wall clock shows a later millisecond, so two timestamps taken before and
    after this call differ.
    """
    @spec advance_clock() :: :ok
    def advance_clock do
      start = SuperPi.Clock.System.system_ms()
      eventually(fn -> SuperPi.Clock.System.system_ms() > start end, interval: 1, timeout: 1_000)
      :ok
    end

    # Deadlines are real time on purpose: they bound how long a test waits, whatever the virtual clock
    # says. The real clock of `SuperPi.Clock` is the one place that reads it.
    defp monotonic_ms, do: SuperPi.Clock.System.monotonic_ms()
  end
end
