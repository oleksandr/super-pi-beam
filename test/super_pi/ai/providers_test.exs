defmodule SuperPi.AI.ProvidersTest do
  use ExUnit.Case, async: true

  alias SuperPi.AI.Providers
  alias SuperPi.Testing.Config, as: TestConfig

  defmodule Custom do
    @behaviour SuperPi.AI.Provider

    def id, do: "custom"
    def handles?(model), do: String.starts_with?(model, "acme-")
    def configured?, do: true
    def models, do: [%{"id" => "acme-1", "label" => "Acme 1"}]
    def generate(_payload, _opts), do: {:ok, %{"role" => "assistant", "content" => []}}
  end

  setup do
    Enum.each(["GEMINI_API_KEY", "ANTHROPIC_API_KEY", "OPENAI_API_KEY"], &TestConfig.delete_env/1)

    TestConfig.put(:mock_llm, false)

    Enum.each(
      [:providers, :gemini_api_key, :anthropic_api_key, :openai_api_key, :openai_auth_command],
      &TestConfig.delete/1
    )

    :ok
  end

  describe "resolve/1 fails closed" do
    test "a model without a provider is an error, not an echo" do
      assert {:error, {:no_provider, "llama-3-70b"}} = Providers.resolve("llama-3-70b")
      assert {:error, {:no_provider, "mistral-large"}} = Providers.resolve("mistral-large")
    end

    test "claude and gpt models have a provider, which is not configured without a key" do
      assert {:error, {:not_configured, "anthropic"}} = Providers.resolve("claude-sonnet-5-5")
      assert {:error, {:not_configured, "openai"}} = Providers.resolve("gpt-5")
    end

    test "a configured key makes them resolvable" do
      TestConfig.put(:anthropic_api_key, "k")
      TestConfig.put(:openai_api_key, "k")

      assert {:ok, SuperPi.AI.Providers.Anthropic, "claude-sonnet-5-5"} =
               Providers.resolve("claude-sonnet-5-5")

      assert {:ok, SuperPi.AI.Providers.Anthropic, "claude-opus-5-5"} =
               Providers.resolve("anthropic/claude-opus-5-5")

      assert {:ok, SuperPi.AI.Providers.OpenAI, "gpt-5"} = Providers.resolve("openai/gpt-5")
      assert {:ok, SuperPi.AI.Providers.OpenAI, "o3-mini"} = Providers.resolve("o3-mini")
    end

    test "a Gemini model without a key is an error" do
      assert {:error, {:not_configured, "gemini"}} = Providers.resolve("gemini-3-flash-preview")
    end

    test "error messages name the model or provider" do
      assert Providers.format_error({:no_provider, "gpt-5"}) =~ "gpt-5"
      assert Providers.format_error({:not_configured, "gemini"}) =~ "gemini"
    end
  end

  describe "resolve/1 with a configured Gemini key" do
    setup do
      TestConfig.put(:gemini_api_key, "test-key")
    end

    test "maps harness aliases and prefixes to Gemini models" do
      assert {:ok, SuperPi.AI.Providers.Gemini, "gemini-3-flash-preview"} =
               Providers.resolve("super-pi-fast")

      assert {:ok, _, "gemini-3.1-pro-preview"} = Providers.resolve("super-pi-planner")

      assert {:ok, _, "gemini-3-flash-preview"} =
               Providers.resolve("google/gemini-3-flash-preview")
    end

    test "still rejects models that no provider handles" do
      assert {:error, {:no_provider, "llama-x"}} = Providers.resolve("llama-x")
    end
  end

  describe "custom providers (escape hatch)" do
    test "a registered provider serves its models" do
      TestConfig.put(:providers, [Custom, SuperPi.AI.Providers.Gemini])
      assert {:ok, Custom, "acme-1"} = Providers.resolve("acme-1")
    end

    test "providers earlier in the list win" do
      defmodule Greedy do
        def id, do: "greedy"
        def handles?(_), do: true
        def configured?, do: true
        def models, do: []
        def generate(_, _), do: {:ok, %{}}
      end

      TestConfig.put(:providers, [Greedy, Custom])
      assert {:ok, Greedy, _} = Providers.resolve("acme-1")
    end

    test "the catalog lists registered providers with availability" do
      TestConfig.put(:providers, [Custom, SuperPi.AI.Providers.Gemini])
      catalog = Providers.catalog()

      assert %{"provider" => "custom", "available" => true} =
               Enum.find(catalog, &(&1["id"] == "acme-1"))

      assert %{"available" => false} = Enum.find(catalog, &(&1["id"] == "gemini-3-flash-preview"))
      # Anthropic is not in this list
      refute Enum.any?(catalog, &String.starts_with?(&1["id"], "claude-"))
    end
  end

  describe "mock mode" do
    test "serves every model through the mock provider only when enabled" do
      TestConfig.put(:mock_llm, true)

      assert {:ok, SuperPi.AI.Providers.Mock, "claude-sonnet-5-5"} =
               Providers.resolve("claude-sonnet-5-5")

      {:ok, msg} =
        SuperPi.AI.Providers.Mock.generate(
          %{messages: [%{"role" => "user", "content" => "hi"}]},
          []
        )

      assert [%{"text" => "Echo: hi"}] = msg["content"]
    end
  end
end
