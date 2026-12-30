defmodule SuperPi.AI.OpenAIAuthTest do
  use ExUnit.Case, async: false
  use ExUnitProperties

  alias SuperPi.AI.Provider
  alias SuperPi.AI.Providers.OpenAI
  alias SuperPi.AI.Providers.OpenAI.Auth
  alias SuperPi.Clock
  alias SuperPi.Testing.Wait

  @moduletag :tmp_dir
  @keys [
    :openai_api_key,
    :openai_auth_command,
    :openai_auth_timeout_ms,
    :openai_auth_cache_ttl_ms,
    :openai_auth_cache_entries_max
  ]

  setup %{tmp_dir: dir} do
    saved = Enum.map(@keys, &{&1, Application.fetch_env(:super_pi, &1)})
    api_key = System.get_env("OPENAI_API_KEY")
    Enum.each(@keys, &Application.delete_env(:super_pi, &1))
    System.delete_env("OPENAI_API_KEY")
    :ets.delete_all_objects(Auth)

    on_exit(fn ->
      :ets.delete_all_objects(Auth)

      Enum.each(saved, fn
        {key, {:ok, value}} -> Application.put_env(:super_pi, key, value)
        {key, :error} -> Application.delete_env(:super_pi, key)
      end)

      if api_key,
        do: System.put_env("OPENAI_API_KEY", api_key),
        else: System.delete_env("OPENAI_API_KEY")
    end)

    {:ok, command: Path.join(dir, "token")}
  end

  defp script(command, body) do
    File.write!(command, "#!/bin/sh\n" <> body)
    File.chmod!(command, 0o700)
    Application.put_env(:super_pi, :openai_auth_command, command)
  end

  test "concurrent requests reuse the cached stdout token and ignore stderr diagnostics", %{
    command: command
  } do
    script(
      command,
      ~s(printf x >> "$0.count"\nprintf 'refreshing login\\n' >&2\nprintf bearer-token)
    )

    tasks = for _ <- 1..5, do: Task.async(fn -> Auth.token(command) end)
    assert Enum.map(tasks, &Task.await/1) == List.duplicate({:ok, "bearer-token"}, 5)
    assert File.read!(command <> ".count") == "x"
  end

  test "refreshes opaque tokens after the cache TTL", %{command: command} do
    Application.put_env(:super_pi, :openai_auth_cache_ttl_ms, 20)
    script(command, ~s(cat "$0.value"))
    File.write!(command <> ".value", "first")
    assert {:ok, "first"} = Auth.token(command)
    File.write!(command <> ".value", "second")

    # Reading the token does not renew the cache entry, so polling waits out the 20 ms TTL.
    Wait.eventually(fn -> Auth.token(command) == {:ok, "second"} end,
      message: "the cache entry to expire"
    )
  end

  test "does not cache JWTs near expiry and rejects expired JWTs", %{command: command} do
    script(command, ~s(cat "$0.value"))
    near_expiry = jwt(System.system_time(:second) + 10)
    File.write!(command <> ".value", near_expiry)
    assert {:ok, ^near_expiry} = Auth.token(command)
    File.write!(command <> ".value", jwt(System.system_time(:second) - 1))
    assert {:error, :openai_auth_expired} = Auth.token(command)
  end

  test "a failed command exposes its exit status and stderr through the provider", %{
    command: command
  } do
    script(command, "printf 'login expired' >&2\nexit 7")
    assert {:error, reason} = OpenAI.generate(%{model: "gpt-6-astra"}, [])
    assert reason == {:openai_auth_failed, 7, "login expired"}
    assert Provider.format_error(reason) == "OpenAI auth command failed (exit 7): login expired"
    script(command, "printf renewed-token")
    assert {:ok, "renewed-token"} = Auth.token(command)
  end

  test "a hanging command returns a timeout and the cache server stays usable", %{
    command: command
  } do
    Application.put_env(:super_pi, :openai_auth_timeout_ms, 100)
    script(command, "exec sleep 3")
    {elapsed, result} = :timer.tc(fn -> OpenAI.generate(%{model: "gpt-6-astra"}, []) end)
    assert result == {:error, {:openai_auth_timeout, 100}}
    assert elapsed < 2_000_000
    Application.put_env(:super_pi, :openai_auth_timeout_ms, 2_000)
    script(command, "printf recovered-token")
    assert {:ok, "recovered-token"} = Auth.token(command)
  end

  test "an absent executable and an empty token report the cause", %{command: command} do
    assert {:error, {:openai_auth_failed, :not_found, _}} = Auth.token(command)
    script(command, "exit 0")

    assert {:error, {:openai_auth_failed, 0, "command returned an empty token"}} =
             Auth.token(command)
  end

  test "the command receives EOF on stdin", %{command: command} do
    script(command, "cat >/dev/null\nprintf token-after-eof")
    assert {:ok, "token-after-eof"} = Auth.token(command)
  end

  test "excessive token output stops collection with an explicit error", %{command: command} do
    script(command, "printf '%65537s' x")

    assert {:error, {:openai_auth_failed, :output_limit, "token exceeds 64 KiB"}} =
             Auth.token(command)
  end

  test "ETS cache hit returns without blocking while another command is refreshing", %{
    tmp_dir: dir
  } do
    fast_cmd = Path.join(dir, "fast-token")
    slow_cmd = Path.join(dir, "slow-token")
    started_marker = Path.join(dir, "slow-started")

    write_script(fast_cmd, "printf fast-token")

    write_script(
      slow_cmd,
      ~s(printf started > "#{started_marker}"\nsleep 0.3\nprintf slow-token)
    )

    assert {:ok, "fast-token"} = Auth.token(fast_cmd)

    slow_task = Task.async(fn -> Auth.token(slow_cmd) end)

    Wait.eventually(fn -> File.exists?(started_marker) end,
      message: "slow auth command to start"
    )

    {elapsed_us, result} = :timer.tc(fn -> Auth.token(fast_cmd) end)
    assert result == {:ok, "fast-token"}
    assert elapsed_us < 100_000
    assert {:ok, "slow-token"} = Task.await(slow_task, 2_000)
  end

  test "expired entries are evicted on insert and never returned", %{tmp_dir: dir} do
    expiring_cmd = Path.join(dir, "expiring-token")
    fresh_cmd = Path.join(dir, "fresh-token")

    Application.put_env(:super_pi, :openai_auth_cache_ttl_ms, 20)
    write_script(expiring_cmd, ~s(cat "$0.value"))
    File.write!(expiring_cmd <> ".value", "stale-token")
    assert {:ok, "stale-token"} = Auth.token(expiring_cmd)

    [{^expiring_cmd, "stale-token", expires_at, _seq}] = :ets.lookup(Auth, expiring_cmd)

    Wait.eventually(fn -> Clock.monotonic_ms() >= expires_at end,
      message: "cache entry to pass its expiry timestamp"
    )

    # Inserting a new command prunes the expired entry from ETS.
    Application.put_env(:super_pi, :openai_auth_cache_ttl_ms, 60_000)
    write_script(fresh_cmd, "printf fresh-token")
    assert {:ok, "fresh-token"} = Auth.token(fresh_cmd)
    refute :ets.member(Auth, expiring_cmd)
    assert :ets.member(Auth, fresh_cmd)

    # Even if an expired entry is still present in ETS, Auth.token never returns it.
    expired_at = Clock.monotonic_ms() - 1
    :ets.insert(Auth, {expiring_cmd, "stale-token", expired_at, 0})
    File.write!(expiring_cmd <> ".value", "renewed-token")
    assert {:ok, "renewed-token"} = Auth.token(expiring_cmd)
  end

  test "cache evicts oldest entries when reaching :openai_auth_cache_entries_max", %{
    tmp_dir: dir
  } do
    Application.put_env(:super_pi, :openai_auth_cache_entries_max, 2)

    cmd1 = Path.join(dir, "cmd-1")
    cmd2 = Path.join(dir, "cmd-2")
    cmd3 = Path.join(dir, "cmd-3")

    write_script(cmd1, "printf token-1")
    write_script(cmd2, "printf token-2")
    write_script(cmd3, "printf token-3")

    assert {:ok, "token-1"} = Auth.token(cmd1)
    assert {:ok, "token-2"} = Auth.token(cmd2)
    assert :ets.info(Auth, :size) == 2

    assert {:ok, "token-3"} = Auth.token(cmd3)
    assert :ets.info(Auth, :size) == 2
    refute :ets.member(Auth, cmd1)
    assert :ets.member(Auth, cmd2)
    assert :ets.member(Auth, cmd3)
  end

  property "cache size never exceeds :openai_auth_cache_entries_max across command sequences", %{
    tmp_dir: dir
  } do
    commands =
      for idx <- 1..6, into: %{} do
        path = Path.join(dir, "prop-cmd-#{idx}")
        write_script(path, "printf token-#{idx}")
        {idx, path}
      end

    check all(
            max_entries <- StreamData.integer(1..4),
            sequence <-
              StreamData.list_of(StreamData.integer(1..6), min_length: 1, max_length: 10),
            max_runs: 15
          ) do
      :ets.delete_all_objects(Auth)
      Application.put_env(:super_pi, :openai_auth_cache_entries_max, max_entries)

      for idx <- sequence do
        assert {:ok, "token-#{idx}"} == Auth.token(Map.fetch!(commands, idx))
        assert :ets.info(Auth, :size) <= max_entries
      end
    end
  end

  defp write_script(command, body) do
    File.write!(command, "#!/bin/sh\n" <> body)
    File.chmod!(command, 0o700)
  end

  defp jwt(exp),
    do:
      "header." <>
        Base.url_encode64(Jason.encode!(%{"exp" => exp}), padding: false) <> ".signature"
end
