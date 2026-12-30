defmodule SuperPi.AI.Retry do
  @moduledoc """
  The retry policy that every provider shares.

  A provider answers a retryable failure with `{:retry_after, ms}`. The conversation machine waits
  `ms` and calls the provider again, up to `max_retries/0` times. The machine counts the retries
  in the task state, so the count survives a restart.

  ## Retryable failures

  | Failure | Retryable |
  |---|---|
  | HTTP 408, 409, 429, 500, 502, 503, 504, 529 | yes |
  | any other HTTP status | no |
  | connection refused, reset or closed, and a timeout | yes |
  | a stream that ends without its terminal event | yes |
  | a retryable error event inside the stream | yes |
  | any other transport error (TLS, protocol) | no |

  ## Wait

  `backoff_ms/2` returns `random * min(cap, base * 2^attempt)` (full jitter), where `attempt` is
  the number of retries so far. The `retry-after` header of the server is a lower bound: the wait
  is never shorter. The jitter comes from `SuperPi.Id.random/0`, so tests can seed it.

  | Config key | Default | Meaning |
  |---|---|---|
  | `:llm_retry_base_ms` | `2_000` | backoff ceiling of the first retry |
  | `:llm_retry_cap_ms` | `60_000` | highest backoff ceiling, and the highest `retry-after` that is honored |
  """

  @retryable_statuses [408, 409, 429, 500, 502, 503, 504, 529]
  @retryable_transport [:timeout, :econnrefused, :econnreset, :closed, :epipe]
  @max_retries 3

  @doc "The number of retries after the first call."
  @spec max_retries() :: pos_integer()
  def max_retries, do: @max_retries

  @doc "Whether an HTTP status is worth a retry."
  @spec retryable_status?(term()) :: boolean()
  def retryable_status?(status), do: status in @retryable_statuses

  @doc """
  Whether a transport failure is worth a retry. Takes the exception that Req returns, or its
  reason.
  """
  @spec retryable_transport?(term()) :: boolean()
  def retryable_transport?(%{reason: reason}), do: retryable_transport?(reason)
  def retryable_transport?(reason), do: reason in @retryable_transport

  @doc """
  The wait in milliseconds before retry number `attempt + 1`.

  `attempt` is 0 for the first retry. `floor_ms` is the minimum wait that the server asked for
  (see `retry_after_ms/1`). Options `:base_ms` and `:cap_ms` replace the configured values.
  """
  @spec backoff_ms(non_neg_integer(), non_neg_integer(), keyword()) :: non_neg_integer()
  def backoff_ms(attempt, floor_ms \\ 0, opts \\ [])
      when is_integer(attempt) and attempt >= 0 and is_integer(floor_ms) and floor_ms >= 0 and
             is_list(opts) do
    opts = Keyword.validate!(opts, [:base_ms, :cap_ms])
    base = Keyword.get_lazy(opts, :base_ms, fn -> config(:llm_retry_base_ms, 2_000) end)
    cap = Keyword.get_lazy(opts, :cap_ms, fn -> config(:llm_retry_cap_ms, 60_000) end)

    # `min` first: a large attempt number must not build a huge integer.
    ceiling = if attempt >= 32, do: cap, else: min(cap, base * Bitwise.bsl(1, attempt))
    max(floor_ms, round(SuperPi.Id.random() * ceiling))
  end

  @doc """
  The `retry-after` header of a response as milliseconds, or `0` when it is absent or not a
  number of seconds. A wrong header cannot stall a turn: the value is capped.
  """
  @spec retry_after_ms(Req.Response.t()) :: non_neg_integer()
  def retry_after_ms(%Req.Response{} = resp) do
    with [value | _] <- Req.Response.get_header(resp, "retry-after"),
         {seconds, ""} when seconds >= 0 <- Integer.parse(String.trim(value)) do
      min(seconds * 1_000, config(:llm_retry_cap_ms, 60_000))
    else
      _ -> 0
    end
  end

  defp config(key, default), do: SuperPi.Config.get(key, default)
end
