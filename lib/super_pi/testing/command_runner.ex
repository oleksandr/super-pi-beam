# Compiled only for tests, or when the host app sets `config :super_pi, :testing, true`.
if Mix.env() == :test or Application.compile_env(:super_pi, :testing, false) do
  defmodule SuperPi.Testing.CommandRunner do
    @moduledoc """
    Fake `SuperPi.CommandRunner` for tests.

    Call `install!/1` from a `setup` block. Every call is recorded (`calls/0`). A script is a list of
    `{matcher, result}` rules, first match wins:

    - matcher: an argv prefix (`["git", "status"]`), `:any`, or `fn argv, opts -> boolean end`.
    - result: `{:ok, %{exit: n, out: s}}`, `{:error, term}`, `:block`, `{:block, result}` or
      `fn argv, opts -> result end`.

    Unmatched calls return `{:ok, %{exit: 0, out: ""}}`. A `:block` result parks the caller and sends
    `{:command_blocked, argv}` to the test process. `release/1` lets all parked callers return
    (default result: exit 0, empty output). The state is global, so tests that install it must not
    be `async: true`.
    """

    use GenServer

    @behaviour SuperPi.CommandRunner

    @ok {:ok, %{exit: 0, out: ""}}

    @doc "Starts the fake under the test supervisor and makes it the configured runner."
    def install!(script \\ []) do
      pid = ExUnit.Callbacks.start_supervised!({__MODULE__, script: script, notify: self()})
      previous = Application.fetch_env(:super_pi, :command_runner)
      Application.put_env(:super_pi, :command_runner, __MODULE__)

      ExUnit.Callbacks.on_exit(fn ->
        case previous do
          {:ok, v} -> Application.put_env(:super_pi, :command_runner, v)
          :error -> Application.delete_env(:super_pi, :command_runner)
        end
      end)

      pid
    end

    def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

    @doc "Adds a rule that takes priority over the existing ones."
    def script(matcher, result), do: GenServer.call(__MODULE__, {:script, {matcher, result}})

    @doc "Recorded calls as `{argv, opts}`, oldest first."
    def calls, do: GenServer.call(__MODULE__, :calls)

    @doc "Recorded argv lists, oldest first."
    def argvs, do: Enum.map(calls(), &elem(&1, 0))

    @doc "Lets every parked `:block` caller return `result`."
    def release(result \\ @ok), do: GenServer.call(__MODULE__, {:release, result})

    @impl SuperPi.CommandRunner
    def run(argv, opts), do: GenServer.call(__MODULE__, {:run, argv, opts}, :infinity)

    @impl GenServer
    def init(opts) do
      {:ok,
       %{rules: Keyword.get(opts, :script, []), notify: opts[:notify], calls: [], parked: []}}
    end

    @impl GenServer
    def handle_call({:script, rule}, _from, s), do: {:reply, :ok, %{s | rules: [rule | s.rules]}}
    def handle_call(:calls, _from, s), do: {:reply, Enum.reverse(s.calls), s}

    def handle_call({:release, result}, _from, s) do
      Enum.each(s.parked, fn {from, override} -> GenServer.reply(from, override || result) end)
      {:reply, :ok, %{s | parked: []}}
    end

    def handle_call({:run, argv, opts}, from, s) do
      s = %{s | calls: [{argv, opts} | s.calls]}

      case resolve(s.rules, argv, opts) do
        :block -> park(s, from, argv, nil)
        {:block, result} -> park(s, from, argv, result)
        result -> {:reply, result, s}
      end
    end

    defp park(s, from, argv, override) do
      if s.notify, do: send(s.notify, {:command_blocked, argv})
      {:noreply, %{s | parked: [{from, override} | s.parked]}}
    end

    defp resolve(rules, argv, opts) do
      case Enum.find(rules, fn {matcher, _} -> matches?(matcher, argv, opts) end) do
        nil -> @ok
        {_, fun} when is_function(fun, 2) -> fun.(argv, opts)
        {_, result} -> result
      end
    end

    defp matches?(:any, _argv, _opts), do: true
    defp matches?(fun, argv, opts) when is_function(fun, 2), do: fun.(argv, opts)

    defp matches?(prefix, argv, _opts) when is_list(prefix),
      do: Enum.take(argv, length(prefix)) == prefix
  end
end
