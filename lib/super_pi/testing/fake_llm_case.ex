# Compiled only for tests, or when the host app sets `config :super_pi, :testing, true`.
if Mix.env() == :test or Application.compile_env(:super_pi, :testing, false) do
  defmodule SuperPi.TestSupport.FakeLLMCase do
    @moduledoc """
    ExUnit helpers for `SuperPi.Testing.FakeLLM`.

        setup do
          fake = FakeLLMCase.start!(script: [[{:text, "hi"}]])
          FakeLLMCase.point!(fake, :anthropic)
          %{fake: fake}
        end

        test "...", %{fake: fake} do
          # ... run a request ...
          request = FakeLLMCase.assert_request(fake, path: "/v1/messages")
        end

    `start!/1` and `point!/2` call `ExUnit.Callbacks`, so use them in `setup` or in a test.
    `point!/2` changes `Application` env: tests that call it must not be `async: true`.
    """

    import ExUnit.Assertions

    alias SuperPi.Testing.FakeLLM

    @env_keys [
      :mock_llm,
      :anthropic_api_key,
      :anthropic_base_url,
      :openai_api_key,
      :openai_base_url,
      :gemini_api_key,
      :gemini_base_url,
      :openai_auth_command
    ]

    @doc "Starts a `FakeLLM` under the test supervisor. Options are those of `FakeLLM.start_link/1`."
    @spec start!(keyword()) :: pid()
    def start!(opts \\ []) do
      ExUnit.Callbacks.start_supervised!({FakeLLM, Keyword.put_new(opts, :owner, self())})
    end

    @doc """
    Points a provider (`:anthropic`, `:openai` or `:gemini`) at `fake`, with a test key, and turns
    mock mode off. The previous configuration comes back when the test exits.
    """
    @spec point!(pid(), :anthropic | :openai | :gemini) :: :ok
    def point!(fake, provider) do
      saved = Enum.map(@env_keys, &{&1, Application.fetch_env(:super_pi, &1)})

      ExUnit.Callbacks.on_exit(fn ->
        Enum.each(saved, fn
          {key, {:ok, value}} -> Application.put_env(:super_pi, key, value)
          {key, :error} -> Application.delete_env(:super_pi, key)
        end)
      end)

      url = FakeLLM.url(fake)
      Application.put_env(:super_pi, :mock_llm, false)

      case provider do
        :anthropic ->
          Application.put_env(:super_pi, :anthropic_api_key, "sk-ant-test")
          Application.put_env(:super_pi, :anthropic_base_url, url)

        :openai ->
          Application.delete_env(:super_pi, :openai_auth_command)
          Application.put_env(:super_pi, :openai_api_key, "sk-test")
          Application.put_env(:super_pi, :openai_base_url, url <> "/v1")

        :gemini ->
          Application.put_env(:super_pi, :gemini_api_key, "gemini-test")
          Application.put_env(:super_pi, :gemini_base_url, url <> "/v1beta/models")
      end

      :ok
    end

    @doc """
    Asserts that `fake` recorded a request that matches `matcher`, and returns the first one.

    `matcher` is a function `(request -> boolean)`, or a keyword list. Each key is `:path`,
    `:format`, `:tag` or `:seq` (compared with `==`), or `:body`, a map that must be a subset of
    the decoded body (nested maps are compared the same way).
    """
    @spec assert_request(pid(), (map() -> boolean()) | keyword()) :: map()
    def assert_request(fake, matcher) do
      requests = FakeLLM.requests(fake)

      case Enum.find(requests, &matches?(&1, matcher)) do
        nil ->
          flunk(
            "no recorded request matches #{inspect(matcher)}; recorded: " <>
              inspect(Enum.map(requests, &Map.take(&1, [:seq, :path, :tag])))
          )

        request ->
          request
      end
    end

    @doc "Asserts that no recorded request matches `matcher`."
    @spec refute_request(pid(), (map() -> boolean()) | keyword()) :: :ok
    def refute_request(fake, matcher) do
      case Enum.find(FakeLLM.requests(fake), &matches?(&1, matcher)) do
        nil -> :ok
        request -> flunk("a recorded request matches #{inspect(matcher)}: #{inspect(request)}")
      end
    end

    defp matches?(request, fun) when is_function(fun, 1), do: fun.(request) == true

    defp matches?(request, keyword) when is_list(keyword) do
      Enum.all?(keyword, fn
        {:body, expected} -> subset?(expected, request.body)
        {key, expected} -> Map.get(request, key) == expected
      end)
    end

    defp subset?(expected, actual) when is_map(expected) and is_map(actual) do
      Enum.all?(expected, fn {k, v} ->
        Map.has_key?(actual, k) and subset?(v, Map.get(actual, k))
      end)
    end

    defp subset?(expected, actual), do: expected == actual
  end
end
