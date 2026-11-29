# Compiled only for tests, or when the host app sets `config :super_pi, :testing, true`.
if Mix.env() == :test or Application.compile_env(:super_pi, :testing, false) do
  defmodule SuperPi.Testing.Events do
    @moduledoc """
    Captures the event stream of one conversation for a test, and asserts on it.

    A test that reads logs or sleeps to learn what a conversation did is slow and brittle. The
    conversation already publishes a typed event for each step (`SuperPi.Event`). This module
    records those events in order, then matches them against a pattern or checks them against the
    event grammar.

        events = Events.capture(conversation.id)
        {:ok, _} = Machine.submit(pid, "go")

        Events.assert_sequence(events, ["turn_started", :..., "tool_started", :..., "turn_completed"])
        assert Events.check_grammar(events) == []

    `capture/1` subscribes before it returns, so call it before the action that publishes. The
    collector stops when the test process exits. `log/1` holds every event that was
    published before the call. A turn can end after `Machine.submit/3` returns, so wait for the
    terminal event with `await_sequence/3` before you check the whole turn.

    This module does not use ExUnit, so it compiles in every environment. A failed assertion raises
    `SuperPi.Testing.Events.Error`, which fails the test like any other exception.

    ## Patterns

    A pattern is a list. It matches a contiguous run of the log, wherever that run starts. Each
    element is one of:

      * a string - an event of this type, for example `"tool_started"`
      * a map - an event that has all of these key-value pairs. A value that is a function of
        arity 1 is a predicate on the event value.
      * a function of arity 1 - a predicate on the whole wire map
      * `:_` - exactly one event of any type
      * `:...` - zero or more events of any type
    """

    use GenServer

    alias SuperPi.Event

    defmodule Error do
      @moduledoc "Raised when an events assertion fails."
      defexception [:message]
    end

    defstruct [:pid, :conversation_id]

    @typedoc "A handle that `capture/1` returns."
    @type t :: %__MODULE__{pid: pid(), conversation_id: integer()}

    @typedoc "A wire map as `SuperPi.Event.to_wire/1` builds it."
    @type wire :: map()

    @type element :: String.t() | map() | (wire() -> as_boolean(term())) | :_ | :...
    @type pattern :: [element()]

    @typedoc """
    One broken rule of the event grammar. The tuples name the rule, the turn id, and where it
    applies:

      * `{:tool_unfinished, turn_id, tool_call_id}` - `tool_started` has no result
      * `{:tool_duplicate_result, turn_id, tool_call_id}` - more than one result for one call
      * `{:tool_result_without_start, turn_id, tool_call_id}` - `tool_completed` with no
        `tool_started`
      * `{:tool_started_after_block, turn_id, tool_call_id}` - a blocked call also started
      * `{:tool_duplicate_start, turn_id, tool_call_id}` - the same call started twice
      * `{:turn_unfinished, turn_id}` - `turn_started` has no terminal event
      * `{:turn_duplicate_start, turn_id}` - the same turn started twice
      * `{:turn_duplicate_end, turn_id}` - more than one terminal event for one turn
      * `{:turn_end_without_start, turn_id}` - a terminal event with no `turn_started`
      * `{:turn_end_before_start, turn_id}` - the terminal event comes first
      * `{:seq_decreased, previous, current}` - a `seq` is lower than an earlier one
    """
    @type violation :: tuple()

    @terminal_turn_events ~w(turn_completed turn_error turn_cancelled)

    # --- Capture ---

    @doc """
    Subscribes to the events of `conversation_id` and records them in order.

    The collector is linked to the caller and stops when the caller exits.
    """
    @spec capture(integer()) :: t()
    def capture(conversation_id) do
      {:ok, pid} = GenServer.start_link(__MODULE__, {conversation_id, self()})
      %__MODULE__{pid: pid, conversation_id: conversation_id}
    end

    @doc "The recorded events so far, oldest first, as wire maps."
    @spec log(t()) :: [wire()]
    def log(%__MODULE__{pid: pid}), do: GenServer.call(pid, :log)

    @doc "The types of the recorded events, oldest first."
    @spec types(t() | [wire()]) :: [String.t()]
    def types(source), do: source |> to_log() |> Enum.map(& &1["type"])

    @doc """
    Waits until the log holds a run that matches `pattern`, and returns the log.

    Raises `SuperPi.Testing.Events.Error` after `:timeout` milliseconds (default 5000).
    """
    @spec await_sequence(t(), pattern(), timeout: pos_integer()) :: [wire()]
    def await_sequence(%__MODULE__{pid: pid}, pattern, opts \\ []) do
      validate!(pattern)
      timeout = Keyword.get(opts, :timeout, 5_000)
      ref = make_ref()
      GenServer.cast(pid, {:await, self(), ref, pattern})

      # A real-time deadline for the test, so it is a receive timeout and not SuperPi.Clock.
      receive do
        {^ref, :matched, log} ->
          log
      after
        timeout ->
          GenServer.cast(pid, {:cancel, ref})

          raise Error,
                "timed out after #{timeout} ms waiting for the event sequence " <>
                  "#{inspect(pattern)}; got #{inspect(Enum.map(GenServer.call(pid, :log), & &1["type"]))}"
      end
    end

    # --- Matching ---

    @doc """
    Asserts that the log holds a run of events that matches `pattern`. Returns the log.

    `source` is a capture handle or a list of wire maps. Raises `SuperPi.Testing.Events.Error`
    with the recorded types when it does not match.
    """
    @spec assert_sequence(t() | [wire()], pattern()) :: [wire()]
    def assert_sequence(source, pattern) do
      validate!(pattern)
      log = to_log(source)

      if sequence?(log, pattern) do
        log
      else
        raise Error,
              "event sequence #{inspect(pattern)} not found; got " <>
                inspect(Enum.map(log, & &1["type"]))
      end
    end

    @doc "True when `log` holds a run of events that matches `pattern`."
    @spec sequence?([wire()], pattern()) :: boolean()
    def sequence?(log, pattern) when is_list(log) do
      validate!(pattern)
      log |> suffixes() |> Enum.any?(&match_run(pattern, &1))
    end

    defp match_run([], _events), do: true

    defp match_run([:... | rest], events),
      do: events |> suffixes() |> Enum.any?(&match_run(rest, &1))

    defp match_run([element | rest], [event | events]),
      do: element_matches?(element, event) and match_run(rest, events)

    defp match_run(_pattern, []), do: false

    defp element_matches?(:_, _event), do: true
    defp element_matches?(type, event) when is_binary(type), do: event["type"] == type
    defp element_matches?(fun, event) when is_function(fun, 1), do: !!fun.(event)

    defp element_matches?(%{} = expected, event) do
      Enum.all?(expected, fn
        {key, check} when is_function(check, 1) -> check.(Map.get(event, key)) |> truthy?()
        {key, value} -> Map.get(event, key) == value
      end)
    end

    defp truthy?(value), do: value not in [nil, false]

    defp suffixes([]), do: [[]]
    defp suffixes([_ | rest] = list), do: [list | suffixes(rest)]

    defp validate!(pattern) do
      unless is_list(pattern) and Enum.all?(pattern, &valid_element?/1) do
        raise ArgumentError, "invalid event pattern: #{inspect(pattern)}"
      end

      :ok
    end

    defp valid_element?(element) when element in [:_, :...], do: true
    defp valid_element?(element) when is_binary(element) or is_map(element), do: true
    defp valid_element?(element), do: is_function(element, 1)

    # --- Grammar ---

    @doc """
    Checks a log against the event grammar and returns the violations (an empty list when the log
    is valid).

    Rules:

      * Every `tool_started` has exactly one `tool_completed` with the same `tool_call_id` in the
        same turn. A call that an extension blocks has exactly one `tool_blocked` and no
        `tool_started`.
      * Every `turn_started` has exactly one terminal event (`turn_completed`, `turn_error` or
        `turn_cancelled`) of the same turn, and the terminal event comes later.
      * `seq` never decreases. `seq` is a read of the global counter, not an allocation, so two
        events can carry the same value.

    A log that was captured before the action starts at the start of a turn. A log that ends in
    the middle of a turn has open tools and turns. Pass `complete: false` to leave those out of the
    result.
    """
    @spec check_grammar(t() | [wire()], complete: boolean()) :: [violation()]
    def check_grammar(source, opts \\ []) do
      log = to_log(source)
      complete? = Keyword.get(opts, :complete, true)

      # Tool and turn rules compare events of one turn, so the position in the log is the order.
      indexed = Enum.with_index(log)

      violations =
        tool_violations(indexed, complete?) ++
          turn_violations(indexed, complete?) ++ seq_violations(log)

      Enum.uniq(violations)
    end

    @doc """
    Like `check_grammar/2`, but raises `SuperPi.Testing.Events.Error` when a rule is broken.
    Returns the log.
    """
    @spec assert_grammar(t() | [wire()], complete: boolean()) :: [wire()]
    def assert_grammar(source, opts \\ []) do
      case check_grammar(source, opts) do
        [] -> to_log(source)
        violations -> raise Error, "event grammar violations: #{inspect(violations)}"
      end
    end

    defp tool_violations(indexed, complete?) do
      by_call =
        indexed
        |> Enum.filter(fn {ev, _} ->
          ev["type"] in ~w(tool_started tool_completed tool_blocked)
        end)
        |> Enum.group_by(fn {ev, _} -> {ev["turn_id"], ev["tool_call_id"]} end)

      Enum.flat_map(by_call, fn {{turn, call}, events} ->
        starts = count(events, "tool_started")
        completes = count(events, "tool_completed")
        blocks = count(events, "tool_blocked")
        results = completes + blocks

        List.flatten([
          if(starts > 1, do: [{:tool_duplicate_start, turn, call}], else: []),
          if(blocks > 0 and starts > 0, do: [{:tool_started_after_block, turn, call}], else: []),
          if(starts == 0 and completes > 0,
            do: [{:tool_result_without_start, turn, call}],
            else: []
          ),
          if(results > 1, do: [{:tool_duplicate_result, turn, call}], else: []),
          if(complete? and starts > 0 and results == 0,
            do: [{:tool_unfinished, turn, call}],
            else: []
          )
        ])
      end)
    end

    defp turn_violations(indexed, complete?) do
      by_turn =
        indexed
        |> Enum.filter(fn {ev, _} ->
          ev["type"] == "turn_started" or ev["type"] in @terminal_turn_events
        end)
        |> Enum.group_by(fn {ev, _} -> ev["turn_id"] end)

      Enum.flat_map(by_turn, fn {turn, events} ->
        starts = for {%{"type" => "turn_started"}, i} <- events, do: i
        ends = for {%{"type" => type}, i} <- events, type in @terminal_turn_events, do: i

        List.flatten([
          if(length(starts) > 1, do: [{:turn_duplicate_start, turn}], else: []),
          if(length(ends) > 1, do: [{:turn_duplicate_end, turn}], else: []),
          if(starts == [] and ends != [], do: [{:turn_end_without_start, turn}], else: []),
          if(complete? and starts != [] and ends == [], do: [{:turn_unfinished, turn}], else: []),
          if(starts != [] and ends != [] and Enum.min(ends) < Enum.min(starts),
            do: [{:turn_end_before_start, turn}],
            else: []
          )
        ])
      end)
    end

    defp seq_violations(log) do
      log
      |> Enum.flat_map(fn ev -> if is_integer(ev["seq"]), do: [ev["seq"]], else: [] end)
      |> Enum.chunk_every(2, 1, :discard)
      |> Enum.flat_map(fn
        [previous, current] when current < previous -> [{:seq_decreased, previous, current}]
        _ -> []
      end)
    end

    defp count(events, type), do: Enum.count(events, fn {ev, _} -> ev["type"] == type end)

    defp to_log(%__MODULE__{} = handle), do: log(handle)
    defp to_log(log) when is_list(log), do: log

    # --- Collector ---

    @impl GenServer
    def init({conversation_id, owner}) do
      Process.monitor(owner)
      :ok = Phoenix.PubSub.subscribe(SuperPi.PubSub, Event.topic(conversation_id))
      {:ok, %{conversation_id: conversation_id, log: [], waiters: []}}
    end

    @impl GenServer
    def handle_call(:log, _from, state), do: {:reply, Enum.reverse(state.log), state}

    @impl GenServer
    def handle_cast({:await, from, ref, pattern}, state) do
      log = Enum.reverse(state.log)

      if sequence?(log, pattern) do
        send(from, {ref, :matched, log})
        {:noreply, state}
      else
        {:noreply, %{state | waiters: [{ref, from, pattern} | state.waiters]}}
      end
    end

    def handle_cast({:cancel, ref}, state),
      do: {:noreply, %{state | waiters: Enum.reject(state.waiters, &(elem(&1, 0) == ref))}}

    @impl GenServer
    def handle_info({:conversation_event, id, wire}, %{conversation_id: id} = state) do
      state = %{state | log: [wire | state.log]}
      log = Enum.reverse(state.log)

      {ready, waiting} =
        Enum.split_with(state.waiters, fn {_ref, _from, pattern} -> sequence?(log, pattern) end)

      for {ref, from, _pattern} <- ready, do: send(from, {ref, :matched, log})
      {:noreply, %{state | waiters: waiting}}
    end

    def handle_info({:DOWN, _ref, :process, _pid, _reason}, state), do: {:stop, :normal, state}
    def handle_info(_other, state), do: {:noreply, state}
  end
end
