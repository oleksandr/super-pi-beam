defmodule SuperPi.Plugins.HooksTest do
  use SuperPi.DataCase, async: false

  alias SuperPi.Durable.Storage
  alias SuperPi.Conversation.Machine
  alias SuperPi.Plugins.Hooks, as: HooksJson
  alias SuperPi.TestSupport.Faults

  defp tmp_dir!(label, suffix \\ "") do
    dir =
      Path.join(
        System.tmp_dir!(),
        "ws_more_#{label}_#{System.unique_integer([:positive])}#{suffix}"
      )

    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    dir
  end

  defp put_tmpdir!(dir) do
    old = System.get_env("TMPDIR")
    System.put_env("TMPDIR", dir)

    on_exit(fn ->
      if old, do: System.put_env("TMPDIR", old), else: System.delete_env("TMPDIR")
    end)
  end

  defp safe(fun) do
    {:ok, fun.()}
  rescue
    e -> {:raised, e}
  catch
    kind, reason -> {:caught, kind, reason}
  end

  defp payload, do: %{"toolCall" => %{"name" => "bash", "args" => %{"command" => "ls"}}}

  defp conversation!(agent), do: Storage.create_conversation!(agent: agent)

  describe "hook stdin redirect" do
    test "compound command `cat > OUT; echo '{}'` receives the payload on stdin" do
      dir = tmp_dir!("redir")
      out = Path.join(dir, "out.json")

      _ =
        HooksJson.run_hook_command(
          %{"command" => "cat > #{out}; echo '{}'", "timeout" => 1},
          payload(),
          dir
        )

      assert File.read(out) == {:ok, Jason.encode!(payload())},
             "redirect bound only to the last command, cat read nothing"
    end

    test "a trailing # comment does not swallow the stdin redirect" do
      dir = tmp_dir!("comment")
      out = Path.join(dir, "out.json")

      _ =
        HooksJson.run_hook_command(
          %{"command" => "cat > #{out} # log payload", "timeout" => 1},
          payload(),
          dir
        )

      assert File.read(out) == {:ok, Jason.encode!(payload())}
    end

    test "a TMPDIR that contains a space does not break the hook" do
      dir = tmp_dir!("space", " with space")
      put_tmpdir!(dir)
      out = Path.join(tmp_dir!("spaceout"), "out.json")

      result =
        HooksJson.run_hook_command(%{"command" => "cat > #{out}", "timeout" => 1}, payload(), dir)

      assert File.read(out) == {:ok, Jason.encode!(payload())}, "got: #{inspect(result)}"
    end

    test "the stdin temp file is private (mode 0600) while the hook runs" do
      tdir = tmp_dir!("mode")
      put_tmpdir!(tdir)
      out = Path.join(tmp_dir!("modeout"), "ls.txt")

      cmd = "for f in #{tdir}/hook_in_*.json; do ls -l \"$f\" > #{out}; done; echo '{}'"
      script = Path.join(tdir, "hook.sh")
      File.write!(script, cmd <> "\n")

      _ =
        HooksJson.run_hook_command(
          %{"command" => "sh #{script}", "timeout" => 1},
          payload(),
          tdir
        )

      listing = File.read!(out)
      assert String.starts_with?(listing, "-rw-------"), "temp file mode: #{listing}"
    end
  end

  describe "hook timeout cleanup" do
    setup do
      tdir = tmp_dir!("timeout")
      put_tmpdir!(tdir)
      secs = 40_000 + rem(System.unique_integer([:positive]), 9_000)
      pattern = "sleep #{secs}"
      on_exit(fn -> System.cmd("pkill", ["-f", pattern]) end)

      result =
        HooksJson.run_hook_command(%{"command" => pattern, "timeout" => 1}, payload(), tdir)

      assert result == {:error, :hook_timeout}
      %{tdir: tdir, pattern: pattern}
    end

    test "the child process does not survive the timeout", %{pattern: pattern} do
      # The kill reaches the OS process a moment after the call returns.
      survivors = fn ->
        {out, _} = System.cmd("pgrep", ["-f", pattern])
        String.trim(out)
      end

      try do
        SuperPi.Testing.Wait.eventually(fn -> survivors.() == "" end, timeout: 2_000)
      rescue
        ExUnit.AssertionError -> :ok
      end

      assert survivors.() == "", "orphaned hook process(es): #{survivors.()}"
    end

    test "the stdin temp file is removed after the timeout", %{tdir: tdir} do
      SuperPi.Testing.Wait.eventually(
        fn -> Path.wildcard(Path.join(tdir, "hook_in_*.json")) == [] end,
        message: "the stdin temp file to be removed"
      )
    end
  end

  describe "Stop hook loop" do
    setup do
      Process.flag(:trap_exit, true)
      dir = tmp_dir!("stop")
      log = Path.join(dir, "stop.log")
      script = Path.join(dir, "stop.sh")

      File.write!(script, """
      cat >> #{log}
      echo >> #{log}
      echo '{"decision":"continue","reason":"again"}'
      """)

      hooks = Path.join(dir, "hooks.json")

      File.write!(
        hooks,
        Jason.encode!(%{"s" => %{"Stop" => [%{"command" => "sh #{script}", "timeout" => 1}]}})
      )

      conv =
        conversation!(%{"hooksFiles" => [hooks], "workspacePaths" => [dir], "appDataDir" => dir})

      {:ok, pid} =
        Machine.start_link(
          conversation_id: conv.id,
          extensions: [HooksJson],
          llm_responder: fn _p, _c -> {:ok, Faults.text_msg("done")} end
        )

      on_exit(fn -> Process.exit(pid, :kill) end)
      %{pid: pid, log: log}
    end

    test "an always-continuing Stop hook cannot loop forever", %{pid: pid} do
      result =
        try do
          Machine.submit(pid, "hi", timeout: 2_500)
        catch
          :exit, reason -> {:exit, reason}
        end

      Process.exit(pid, :kill)
      SuperPi.Testing.Wait.await_down(pid)
      assert {:ok, _} = result, "run did not end: #{inspect(result)}"
    end

    test "the second Stop payload carries stopHookActive: true", %{pid: pid, log: log} do
      _ =
        try do
          Machine.submit(pid, "hi", timeout: 1_500)
        catch
          :exit, reason -> {:exit, reason}
        end

      Process.exit(pid, :kill)
      SuperPi.Testing.Wait.await_down(pid)

      payloads =
        log
        |> File.read!()
        |> String.split("\n", trim: true)
        |> Enum.map(&Jason.decode!/1)

      assert length(payloads) >= 2
      assert Enum.at(payloads, 1)["stopHookActive"] == true
    end
  end

  describe "after_tool, after_tools and hook arguments" do
    test "PostInvocation hooks run in after_tools" do
      dir = tmp_dir!("postinv")
      marker = Path.join(dir, "ran")
      hooks = Path.join(dir, "hooks.json")

      File.write!(
        hooks,
        Jason.encode!(%{
          "p" => %{
            "PostInvocation" => [
              %{
                "command" =>
                  "touch #{marker}; echo '{\"terminationBehavior\":\"force_continue\"}'",
                "timeout" => 1
              }
            ]
          }
        })
      )

      conv =
        conversation!(%{"hooksFiles" => [hooks], "workspacePaths" => [dir], "appDataDir" => dir})

      _ = HooksJson.after_tools([%{"output" => "ok"}], %{conversation_id: conv.id})

      assert File.exists?(marker), "PostInvocation hook was never executed"
    end

    test "after_tool with is_error and a map output does not raise" do
      conv = conversation!(%{"hooksFiles" => [], "workspacePaths" => [File.cwd!()]})

      result =
        safe(fn ->
          HooksJson.after_tool("bash", %{}, %{"is_error" => true, "output" => %{"code" => 1}}, %{
            conversation_id: conv.id
          })
        end)

      assert {:ok, {:ok, _}} = result, "got: #{inspect(result)}"
    end

    test "non-JSON-encodable tool args do not raise in run_hook_command" do
      dir = tmp_dir!("enc")
      bad = %{"toolCall" => %{"name" => "bash", "args" => %{"x" => {:a, :tuple}}}}

      result =
        safe(fn ->
          HooksJson.run_hook_command(%{"command" => "echo '{}'", "timeout" => 1}, bad, dir)
        end)

      assert {:ok, {:error, _}} = result, "got: #{inspect(result)}"
    end
  end

  defp write_hooks!(dir, event, handlers_or_groups) do
    path = Path.join(dir, "hooks.json")
    File.write!(path, Jason.encode!(%{"sec" => %{event => handlers_or_groups}}))
    path
  end

  defp pre_tool_hooks!(dir, matcher, command, extra \\ %{}) do
    write_hooks!(dir, "PreToolUse", [
      %{"matcher" => matcher, "hooks" => [Map.merge(%{"command" => command}, extra)]}
    ])
  end

  defp run_pre_tool(hooks_file, tool, args) do
    conv = conversation!(%{"hooksFiles" => [hooks_file], "workspacePaths" => [File.cwd!()]})
    HooksJson.before_tool(tool, args, %{conversation_id: conv.id})
  end

  describe "HooksJson PreToolUse fails open" do
    test "a hook that times out blocks the tool" do
      file = pre_tool_hooks!(tmp_dir!("hk_timeout"), "*", "sleep 5", %{"timeout" => 1})
      assert {:block, _} = run_pre_tool(file, "bash", %{"command" => "rm -rf /"})
    end

    test "a hook that exits with code 2 blocks the tool" do
      file = pre_tool_hooks!(tmp_dir!("hk_exit"), "*", "exit 2")
      assert {:block, _} = run_pre_tool(file, "bash", %{"command" => "rm -rf /"})
    end

    test "decision ask does not silently allow the tool" do
      file =
        pre_tool_hooks!(tmp_dir!("hk_ask"), "*", ~s(echo '{"decision":"ask","reason":"confirm"}'))

      refute run_pre_tool(file, "bash", %{"command" => "ls"}) == :allow
    end

    test "decision force_ask does not silently allow the tool" do
      file = pre_tool_hooks!(tmp_dir!("hk_fask"), "*", ~s(echo '{"decision":"force_ask"}'))
      refute run_pre_tool(file, "bash", %{"command" => "ls"}) == :allow
    end
  end

  describe "HooksJson matcher case" do
    test "matcher Bash matches tool bash" do
      assert HooksJson.matcher_matches?("Bash", "bash")
    end

    test "matcher Edit|Write matches tool write" do
      assert HooksJson.matcher_matches?("Edit|Write", "write")
    end

    test "a deny hook with matcher Bash blocks tool bash" do
      file =
        pre_tool_hooks!(tmp_dir!("hk_case"), "Bash", ~s(echo '{"decision":"deny","reason":"no"}'))

      assert {:block, _} = run_pre_tool(file, "bash", %{"command" => "ls"})
    end
  end

  describe "HooksJson SessionStart" do
    test "re-running before_agent_start does not duplicate the injected section" do
      dir = tmp_dir!("hk_start")

      file =
        write_hooks!(dir, "SessionStart", [
          %{"command" => ~s(echo '{"injectSteps":[{"systemMessage":{"systemMessage":"hello"}}]}')}
        ])

      conv = conversation!(%{})
      ctx = %{conversation_id: conv.id}
      cfg0 = %{"hooksFiles" => [file], "workspacePaths" => [dir]}

      # The machine persists the returned config and calls the hook again on every LLM request.
      {:ok, cfg1} = HooksJson.before_agent_start(cfg0, ctx)
      {:ok, cfg2} = HooksJson.before_agent_start(cfg1, ctx)
      {:ok, cfg3} = HooksJson.before_agent_start(cfg2, ctx)

      sections =
        Enum.filter(Map.get(cfg3, "systemSections", []), &(&1["id"] == "session_start_hooks"))

      assert length(sections) == 1, "#{length(sections)} duplicate sections after 3 requests"
    end
  end

  describe "HooksJson malformed hooks.json crashes the machine" do
    test "SessionStart set to null" do
      dir = tmp_dir!("hk_null")
      file = write_hooks!(dir, "SessionStart", nil)
      conv = conversation!(%{})

      assert {:ok, _} =
               HooksJson.before_agent_start(
                 %{"hooksFiles" => [file], "workspacePaths" => [dir]},
                 %{conversation_id: conv.id}
               )
    end

    test "PreToolUse handler without a command" do
      file =
        write_hooks!(tmp_dir!("hk_nocmd"), "PreToolUse", [
          %{"matcher" => "*", "hooks" => [%{"type" => "command"}]}
        ])

      result = run_pre_tool(file, "bash", %{})
      assert result == :allow or match?({:block, _}, result)
    end

    test "PreToolUse handler with a string timeout" do
      file = pre_tool_hooks!(tmp_dir!("hk_strto"), "*", "echo '{}'", %{"timeout" => "5"})
      result = run_pre_tool(file, "bash", %{})
      assert result == :allow or match?({:block, _}, result)
    end

    test "PreToolUse matcher that is not a string" do
      file =
        write_hooks!(tmp_dir!("hk_matcher"), "PreToolUse", [
          %{"matcher" => 5, "hooks" => [%{"command" => "echo '{}'"}]}
        ])

      result = run_pre_tool(file, "bash", %{})
      assert result == :allow or match?({:block, _}, result)
    end
  end
end
