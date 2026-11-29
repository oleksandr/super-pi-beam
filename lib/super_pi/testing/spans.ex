# Compiled only for tests, or when the host app sets `config :super_pi, :testing, true`.
if Mix.env() == :test or Application.compile_env(:super_pi, :testing, false) do
  defmodule SuperPi.Testing.Spans do
    @moduledoc """
    Routes OpenTelemetry spans to the test process, and reads them.

    `config/test.exs` selects the simple span processor, which exports each span as it ends.
    `collect/0` points that processor at the calling process. Each finished span then arrives as a
    `{:span, span}` message.

        Spans.collect()
        {:ok, _} = Machine.submit(pid, "go")

        spans = Spans.await(["super_pi.turn", "execute_tool read"])
        [turn] = Spans.by_name(spans, "super_pi.turn")
        assert Spans.attributes(turn)["super_pi.conversation.id"] == conversation.id

    The processor exports on its own process, so a span can arrive a moment after `end_span`
    returns. `await/2` therefore waits for named spans. It does not wait for a quiet period. Wait
    for the span that ends last, usually the parent (`super_pi.turn` or the request span). The
    processor handles the spans in the order they end, and a child ends before its parent, so by
    the time the parent arrives the children are in the mailbox too. `drain/0` returns them.

    The exporter is global to the VM. Use `collect/0` only in `async: false` tests. A span from a
    process of another test goes to the same mailbox. The setting stays after the test, and a
    span that is sent to an exited process is dropped, so nothing needs to be reset.

    This module does not use ExUnit, so it compiles in every environment.
    """

    require Record

    Record.defrecordp(
      :span,
      Record.extract(:span, from_lib: "opentelemetry/include/otel_span.hrl")
    )

    Record.defrecordp(
      :status,
      Record.extract(:status, from_lib: "opentelemetry_api/include/opentelemetry.hrl")
    )

    @typedoc "An exported span record. Read it with the functions of this module."
    @opaque span :: tuple()

    @doc "Sends every span that ends from now on to the calling process."
    @spec collect() :: :ok
    def collect do
      :otel_simple_processor.set_exporter(:otel_exporter_pid, self())
      :ok
    end

    @doc """
    Waits for spans whose names start with each prefix of `expected`, and returns every span that
    arrived, oldest first.

    `expected` is a prefix or a list of prefixes. A prefix that appears twice needs two spans.
    Raises `RuntimeError` and names the missing prefixes when no span arrives for `:timeout`
    milliseconds (default 5000). The timeout restarts with each span, so the wait has no
    wall-clock deadline and `SuperPi.Clock` is not involved.
    """
    @spec await(String.t() | [String.t()], timeout: pos_integer()) :: [span()]
    def await(expected, opts \\ []) do
      timeout = Keyword.get(opts, :timeout, 5_000)
      do_await(List.wrap(expected), [], timeout)
    end

    defp do_await(expected, acc, timeout) do
      case missing(expected, acc) do
        [] ->
          Enum.reverse(acc)

        missing ->
          receive do
            {:span, s} -> do_await(expected, [s | acc], timeout)
          after
            timeout ->
              raise "timed out waiting for spans #{inspect(missing)}; got " <>
                      inspect(acc |> Enum.reverse() |> Enum.map(&name/1))
          end
      end
    end

    # Each expected prefix consumes one span, so a repeated prefix needs that many spans.
    defp missing(expected, spans) do
      {missing, _spans} =
        Enum.reduce(expected, {[], spans}, fn prefix, {missing, left} ->
          case Enum.find_index(left, &String.starts_with?(name(&1), prefix)) do
            nil -> {[prefix | missing], left}
            index -> {missing, List.delete_at(left, index)}
          end
        end)

      Enum.reverse(missing)
    end

    @doc "Returns the spans that already arrived and are not read yet, oldest first. It does not wait."
    @spec drain() :: [span()]
    def drain do
      receive do
        {:span, s} -> [s | drain()]
      after
        0 -> []
      end
    end

    @doc "The spans of `spans` whose name starts with `prefix`."
    @spec by_name([span()], String.t()) :: [span()]
    def by_name(spans, prefix), do: Enum.filter(spans, &String.starts_with?(name(&1), prefix))

    @doc "The span name."
    @spec name(span()) :: String.t()
    def name(s), do: span(s, :name)

    @doc "The span attributes as a map."
    @spec attributes(span()) :: map()
    def attributes(s), do: s |> span(:attributes) |> :otel_attributes.map()

    @doc "`:ok`, `:error` or `:unset`."
    @spec status_code(span()) :: :ok | :error | :unset
    def status_code(s) do
      case span(s, :status) do
        :undefined -> :unset
        st -> status(st, :code)
      end
    end

    @doc "The span id."
    @spec id(span()) :: integer()
    def id(s), do: span(s, :span_id)

    @doc "The id of the parent span, or `:undefined` for a root span."
    @spec parent_id(span()) :: integer() | :undefined
    def parent_id(s), do: span(s, :parent_span_id)

    @doc "The trace id."
    @spec trace_id(span()) :: integer()
    def trace_id(s), do: span(s, :trace_id)
  end
end
