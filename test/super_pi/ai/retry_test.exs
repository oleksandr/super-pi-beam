defmodule SuperPi.AI.RetryTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias SuperPi.AI.Retry
  alias SuperPi.Testing.Id, as: TestId

  @opts [base_ms: 2_000, cap_ms: 60_000]

  describe "classification" do
    test "the retryable statuses" do
      for status <- [408, 409, 429, 500, 502, 503, 504, 529],
          do: assert(Retry.retryable_status?(status))
    end

    test "other statuses, 4xx included, are not retryable" do
      for status <- [200, 400, 401, 403, 404, 413, 422, 501, 505, 511, nil, "500"],
          do: refute(Retry.retryable_status?(status))
    end

    test "connection reset, refused, closed and timeout are retryable" do
      for reason <- [:econnreset, :econnrefused, :closed, :timeout, :epipe] do
        assert Retry.retryable_transport?(reason)
        assert Retry.retryable_transport?(%Req.TransportError{reason: reason})
      end
    end

    test "TLS and protocol failures are not retryable" do
      refute Retry.retryable_transport?(%Req.TransportError{
               reason: {:tls_alert, {:bad_certificate, ~c"x"}}
             })

      refute Retry.retryable_transport?(%Req.TransportError{reason: :nxdomain})
      refute Retry.retryable_transport?(%RuntimeError{message: "boom"})
    end
  end

  describe "backoff_ms/3" do
    test "without an installed seed it is the ceiling, which doubles up to the cap" do
      assert for(n <- 0..7, do: Retry.backoff_ms(n, 0, @opts)) ==
               [2_000, 4_000, 8_000, 16_000, 32_000, 60_000, 60_000, 60_000]
    end

    test "a huge attempt number gives the cap" do
      assert Retry.backoff_ms(10_000, 0, @opts) == 60_000
    end

    test "the same seed gives the same delays, and a different seed gives other delays" do
      TestId.install(11)
      first = for n <- 0..5, do: Retry.backoff_ms(n, 0, @opts)
      TestId.install(11)
      assert first == for(n <- 0..5, do: Retry.backoff_ms(n, 0, @opts))
      TestId.install(12)
      refute first == for(n <- 0..5, do: Retry.backoff_ms(n, 0, @opts))
    end

    test "the server's retry-after is a minimum" do
      TestId.install(5)
      delays = for _ <- 1..50, do: Retry.backoff_ms(0, 7_000, @opts)
      assert Enum.all?(delays, &(&1 >= 7_000))
      # Above the ceiling of the attempt, the header alone decides.
      assert Enum.uniq(delays) == [7_000]
      # Below it, the jitter can exceed the header.
      assert Enum.any?(for(_ <- 1..50, do: Retry.backoff_ms(4, 1_000, @opts)), &(&1 > 1_000))
    end

    property "the delay lies between the floor and the larger of floor and ceiling" do
      check all(
              attempt <- StreamData.integer(0..40),
              floor <- StreamData.integer(0..90_000),
              seed <- StreamData.integer(),
              max_runs: 200
            ) do
        TestId.install(seed)
        ceiling = min(60_000, 2_000 * Integer.pow(2, min(attempt, 20)))
        delay = Retry.backoff_ms(attempt, floor, @opts)
        assert delay >= floor
        assert delay <= max(floor, ceiling)
      end
    end
  end

  describe "retry_after_ms/1" do
    defp resp(headers), do: %Req.Response{status: 429, headers: headers}

    test "reads seconds" do
      assert Retry.retry_after_ms(resp(%{"retry-after" => ["7"]})) == 7_000
    end

    test "caps a huge value, and ignores a missing or invalid header" do
      assert Retry.retry_after_ms(resp(%{"retry-after" => ["99999"]})) == 60_000
      assert Retry.retry_after_ms(resp(%{})) == 0
      assert Retry.retry_after_ms(resp(%{"retry-after" => ["soon"]})) == 0
      assert Retry.retry_after_ms(resp(%{"retry-after" => ["-3"]})) == 0
    end
  end
end
