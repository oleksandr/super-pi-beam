# Compiled only for tests, or when the host app sets `config :super_pi, :testing, true`.
if Mix.env() == :test or Application.compile_env(:super_pi, :testing, false) do
  defmodule SuperPi.Testing.FakeLLM do
    @moduledoc """
    A local server that plays the part of a model API, for tests. It speaks four wire formats:
    Anthropic messages, OpenAI chat completions, OpenAI responses and Gemini streams. A test points
    the real provider at it, so a request passes the provider, Req, SSE parsing and
    `SuperPi.AI.StreamNormalizer`, and the test can inject every stream fault.

        {:ok, fake} = FakeLLM.start_link(script: [[{:text, "Hello"}, {:usage, 12, 3}]])
        Application.put_env(:super_pi, :anthropic_base_url, FakeLLM.url(fake))
        # ... run a turn on a claude-* model ...
        [%{body: body}] = FakeLLM.requests(fake)

    `SuperPi.TestSupport.FakeLLMCase` (`fake_llm_case.ex` in this folder), which starts a fake,
    points a provider at it, restores the configuration on exit, and has `assert_request/2`.

    ## Scripts

    A script is a list of turns. One request consumes one turn, and a turn is a list of steps. The
    fake picks the script by a tag, because provider requests carry no conversation id. Put
    `fake-llm:TAG` anywhere in the system prompt, or send the header `x-fake-llm-script: TAG`. A
    request with no tag uses the `:default` script. A tag with no script, or a script with no turn
    left, gets HTTP 500 and is still recorded.

    | Step | Effect |
    |---|---|
    | `{:text, string}` | a text delta |
    | `{:tool_call, name, args}` or `{:tool_call, id, name, args}` | a tool call. `args` is a map, or a string sent as the raw (possibly invalid) JSON |
    | `{:usage, input, output}` | token counts of the reply (default 10 and 5) |
    | `{:status, code}` or `{:status, code, opts}` | an HTTP error instead of a stream. Options: `:retry_after` (seconds), `:headers`, `:body`, `:message`. Must come before any content |
    | `{:stream_error, :overloaded \\| :invalid}` | an error event inside the 200 stream |
    | `{:delay, ms}` | a pause between chunks. It waits on `SuperPi.Clock`, so a virtual clock moves it |
    | `:hang` | holds the connection until `release/1` |
    | `:drop` | kills the connection mid-stream, with no terminating chunk |
    | `:truncate` | ends the stream cleanly with no terminal event |
    | `{:match, fun}` | `fun.(request)` returns steps. Use it to answer by request content |
    | `{:raw, chunks}` | sends the chunks as the whole SSE body (see `sse/2`). The fake adds no framing |

    A turn that ends normally gets its terminal events: stop reason, usage and `[DONE]` or the
    equivalent. `:drop`, `:truncate` and `{:raw, _}` skip them.

    ## Delays and the virtual clock

    A `{:delay, ms}` step asks the server process to arm `SuperPi.Clock.send_after/3`. The server is
    linked to the process that started it, so it reads that test's `SuperPi.Testing.Clock`.
    Start the fake from the test process (or `start_supervised!` in it). The owner gets
    `{:fake_llm, :delay, ms}` when the timer is armed. The test then calls
    `SuperPi.Testing.Clock.advance(ms)` and the stream goes on. Without a virtual clock the delay is
    real.

    ## Messages to the owner

    `{:fake_llm, :request, request}` for every request, `{:fake_llm, :delay, ms}` and
    `{:fake_llm, :hang}` when a step starts to wait.

    A request is `%{seq, path, format, tag, headers, body, raw}`. `body` is the decoded JSON.
    """

    use GenServer

    alias SuperPi.Testing.FakeLLM.Handler

    @type step :: term()
    @type turn :: [step()]
    @type fake :: GenServer.server()

    @doc """
    Starts a fake server on a free port. The calling process owns it: the server is linked to it
    and sends its notifications to it.

    Options: `:script` (turns of the `:default` script), `:scripts` (a map of tag to turns),
    `:chunk_size` (cut every write into pieces of this many bytes), `:owner` (the pid that gets the
    messages, default the caller).
    """
    @spec start_link(keyword()) :: GenServer.on_start()
    def start_link(opts \\ []) do
      GenServer.start_link(__MODULE__, Keyword.put_new(opts, :owner, self()))
    end

    @doc "A child spec, so `start_supervised!({FakeLLM, script: ...})` works."
    @spec child_spec(keyword()) :: Supervisor.child_spec()
    def child_spec(opts) do
      %{
        id: {__MODULE__, make_ref()},
        start: {__MODULE__, :start_link, [opts]},
        restart: :temporary
      }
    end

    @doc "The base URL, for example `http://127.0.0.1:4041`."
    @spec url(fake()) :: String.t()
    def url(fake), do: GenServer.call(fake, :url)

    @doc "Sets the turns of the script `tag`. Replaces turns that are left."
    @spec script(fake(), atom() | String.t(), [turn()]) :: :ok
    def script(fake, tag \\ :default, turns), do: GenServer.call(fake, {:script, tag, turns})

    @doc "Appends one turn to the script `tag`."
    @spec push(fake(), atom() | String.t(), turn()) :: :ok
    def push(fake, tag \\ :default, turn), do: GenServer.call(fake, {:push, tag, turn})

    @doc "Every request so far, oldest first."
    @spec requests(fake()) :: [map()]
    def requests(fake), do: GenServer.call(fake, :requests)

    @doc "The requests that carry the script tag `tag`, oldest first."
    @spec requests(fake(), atom() | String.t()) :: [map()]
    def requests(fake, tag) do
      tag = to_string(tag)
      Enum.filter(requests(fake), &(&1.tag == tag))
    end

    @doc "Lets every connection that waits on a `:hang` step go on. Returns how many it released."
    @spec release(fake()) :: non_neg_integer()
    def release(fake), do: GenServer.call(fake, :release)

    @doc """
    Encodes events as SSE and cuts the bytes into chunks of `chunk_size` bytes, so chunk borders fall
    inside lines. For `{:raw, chunks}` steps. An event is `{name, data}`, `data` or `:done`.
    """
    @spec sse([term()], pos_integer()) :: [binary()]
    def sse(events, chunk_size \\ 37) do
      events
      |> Enum.map_join("", fn
        {name, data} when is_binary(name) -> "event: #{name}\ndata: #{Jason.encode!(data)}\n\n"
        :done -> "data: [DONE]\n\n"
        data -> "data: #{Jason.encode!(data)}\n\n"
      end)
      |> split(chunk_size)
    end

    @doc false
    @spec split(binary(), pos_integer() | nil) :: [binary()]
    def split(bin, nil), do: [bin]
    def split(bin, n) when byte_size(bin) <= n, do: [bin]

    def split(bin, n) do
      [binary_part(bin, 0, n) | split(binary_part(bin, n, byte_size(bin) - n), n)]
    end

    # --- Server ---

    @impl GenServer
    def init(opts) do
      {:ok, listener} =
        ThousandIsland.start_link(
          port: 0,
          handler_module: Handler,
          handler_options: %{server: self(), chunk_size: opts[:chunk_size]},
          transport_options: [ip: {127, 0, 0, 1}]
        )

      {:ok, {_ip, port}} = ThousandIsland.listener_info(listener)

      scripts =
        opts
        |> Keyword.get(:scripts, %{})
        |> Map.new(fn {tag, turns} -> {to_string(tag), turns} end)

      scripts =
        case Keyword.fetch(opts, :script) do
          {:ok, turns} -> Map.put(scripts, "default", turns)
          :error -> scripts
        end

      {:ok,
       %{
         port: port,
         owner: opts[:owner],
         scripts: scripts,
         requests: [],
         hung: [],
         seq: 0
       }}
    end

    @impl GenServer
    def handle_call(:url, _from, state), do: {:reply, "http://127.0.0.1:#{state.port}", state}

    def handle_call({:script, tag, turns}, _from, state) do
      {:reply, :ok, %{state | scripts: Map.put(state.scripts, to_string(tag), turns)}}
    end

    def handle_call({:push, tag, turn}, _from, state) do
      scripts = Map.update(state.scripts, to_string(tag), [turn], &(&1 ++ [turn]))
      {:reply, :ok, %{state | scripts: scripts}}
    end

    def handle_call(:requests, _from, state), do: {:reply, Enum.reverse(state.requests), state}

    def handle_call(:release, _from, state) do
      Enum.each(state.hung, &GenServer.reply(&1, :ok))
      {:reply, length(state.hung), %{state | hung: []}}
    end

    def handle_call({:request, request}, _from, state) do
      tag = tag_of(request)
      request = Map.merge(request, %{seq: state.seq + 1, tag: tag})
      key = tag || "default"
      send(state.owner, {:fake_llm, :request, request})

      {turn, scripts} =
        case Map.fetch(state.scripts, key) do
          {:ok, [turn | rest]} ->
            {turn, Map.put(state.scripts, key, rest)}

          {:ok, []} ->
            {[{:status, 500, message: "fake-llm: script #{key} has no turn left"}], state.scripts}

          :error ->
            {[{:status, 500, message: "fake-llm: no script for tag #{key}"}], state.scripts}
        end

      {:reply, {turn, request},
       %{state | requests: [request | state.requests], scripts: scripts, seq: state.seq + 1}}
    end

    def handle_call({:delay, ms}, from, state) do
      # Arm first, then tell the owner, so the owner can advance the clock as soon as it hears.
      SuperPi.Clock.send_after(self(), {:wake, from}, ms)
      send(state.owner, {:fake_llm, :delay, ms})
      {:noreply, state}
    end

    def handle_call(:hang, from, state) do
      send(state.owner, {:fake_llm, :hang})
      {:noreply, %{state | hung: [from | state.hung]}}
    end

    @impl GenServer
    def handle_info({:wake, from}, state) do
      GenServer.reply(from, :ok)
      {:noreply, state}
    end

    def handle_info(_other, state), do: {:noreply, state}

    # The header wins. Otherwise the first `fake-llm:TAG` in the raw body, which holds the system
    # prompt in every wire format.
    defp tag_of(%{headers: headers, raw: raw}) do
      case Map.get(headers, "x-fake-llm-script") do
        nil ->
          case Regex.run(~r/fake-llm:([A-Za-z0-9_-]+)/, raw) do
            [_, tag] -> tag
            nil -> nil
          end

        tag ->
          tag
      end
    end
  end
end
