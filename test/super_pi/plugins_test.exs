defmodule SuperPi.PluginsTest do
  use SuperPi.DataCase, async: false

  alias SuperPi.Plugins

  alias SuperPi.Plugins.{
    AutoCommit,
    ConfirmDestructive,
    CustomCompaction,
    GitCheckpoint,
    Handoff,
    InlineBash,
    JevRouter,
    PromptCustomizer,
    ProtectedPaths,
    Questionnaire,
    StructuredOutput,
    Subagent,
    Todo
  }

  alias SuperPi.Durable.Storage

  alias SuperPi.Durable.Schemas.Conversation

  alias SuperPi.Harness

  setup do
    SuperPi.Tools.ensure_catalog_ets!()
    :ok
  end

  describe "Plugin Registry & Resolution" do
    test "lists and catalogs the built-in plugins" do
      plugins = Plugins.list()
      assert length(plugins) >= 13
      assert GitCheckpoint in plugins
      assert JevRouter in plugins
      assert Handoff in plugins
      assert ProtectedPaths in plugins
      assert InlineBash in plugins
      assert StructuredOutput in plugins
      assert Subagent in plugins
      assert Questionnaire in plugins
      assert CustomCompaction in plugins
      assert Todo in plugins
      assert PromptCustomizer in plugins

      catalog = Plugins.catalog()
      assert length(catalog) == length(plugins)
      assert Enum.all?(catalog, &(&1.id != nil and &1.name != nil and &1.description != nil))
    end

    test "resolves plugins by atom, string, alias, and declarative tuples" do
      assert Plugins.resolve(:protected_paths) == ProtectedPaths
      assert Plugins.resolve("protected-paths") == ProtectedPaths
      assert Plugins.resolve("jev-router") == JevRouter

      assert Plugins.resolve({:inline_bash, [timeout_ms: 5000]}) ==
               {InlineBash, [timeout_ms: 5000]}

      assert Plugins.resolve({"subagent", [timeout_ms: 5000]}) == {Subagent, [timeout_ms: 5000]}

      resolved =
        Plugins.resolve_all([
          :protected_paths,
          "jev-router",
          {StructuredOutput, [terminating: true]},
          :unknown_plugin
        ])

      assert resolved == [ProtectedPaths, JevRouter, {StructuredOutput, [terminating: true]}]
    end
  end

  describe "ProtectedPaths Plugin" do
    test "allows safe paths and blocks protected files" do
      assert ProtectedPaths.before_tool("read", %{"path" => "lib/app.ex"}, %{}) == :allow
      assert ProtectedPaths.before_tool("write", %{"path" => "src/main.rs"}, %{}) == :allow

      assert {:block, msg1} = ProtectedPaths.before_tool("write", %{"path" => ".env"}, %{})
      assert msg1 =~ "path '.env' is protected"

      assert {:block, msg2} =
               ProtectedPaths.before_tool("edit", %{"path" => "config/.env.prod"}, %{})

      assert msg2 =~ "is protected"

      assert {:block, msg3} = ProtectedPaths.before_tool("read", %{"path" => ".git/config"}, %{})
      assert msg3 =~ "is protected"

      assert {:block, msg4} = ProtectedPaths.before_tool("write", %{"path" => "id_rsa"}, %{})
      assert msg4 =~ "is protected"
    end

    test "guards git_inspect revisions, paths and directory" do
      for args <- [
            %{"operation" => "diff", "args" => ["--", ".env"]},
            %{"operation" => "diff", "args" => ["HEAD", "--", "config/.env.prod"]},
            %{"operation" => "log", "args" => ["-p", "--", "keys/id_rsa"]},
            %{"operation" => "log", "args" => ["HEAD:.env"]},
            %{"operation" => "diff", "args" => ["HEAD:.git/config"]},
            %{"operation" => "status", "cd" => ".ssh"}
          ] do
        assert {:block, msg} = ProtectedPaths.before_tool("git_inspect", args, %{})
        assert msg =~ "is protected", inspect(args)
      end

      for args <- [
            %{"operation" => "diff", "args" => ["main...HEAD", "--stat"]},
            %{"operation" => "diff", "args" => ["--", "lib/app.ex", ".gitignore"]},
            %{"operation" => "status", "cd" => "apps/web"},
            %{"operation" => "status"},
            %{"operation" => "log", "args" => nil}
          ] do
        assert ProtectedPaths.before_tool("git_inspect", args, %{}) == :allow, inspect(args)
      end
    end
  end

  describe "InlineBash Plugin" do
    test "ignores regular inputs without !{ patterns" do
      assert InlineBash.on_input("Hello there", %{}) == :continue
      assert InlineBash.on_input("!git status", %{}) == :continue
    end

    test "expands !{command} patterns in place" do
      input = "The answer is !{echo 42} and current dir contains !{echo ok}"
      assert {:transform, output, []} = InlineBash.on_input(input, %{workspace_root: File.cwd!()})
      assert output =~ "The answer is 42"
      assert output =~ "and current dir contains ok"
    end
  end

  describe "StructuredOutput Plugin" do
    test "registers tool and finishes turn with terminate: true" do
      {:ok, cfg} = StructuredOutput.before_agent_start(%{"tools" => []}, %{})
      assert Enum.any?(cfg["tools"], &(&1["name"] == "structured_output"))

      res =
        StructuredOutput.wrap_tool(
          "structured_output",
          %{
            "headline" => "Security Audit",
            "summary" => "All checks passed cleanly.",
            "action_items" => ["Deploy to prod"]
          },
          fn _ -> %{} end,
          %{}
        )

      assert res["output"] =~ "Security Audit"
      assert res["control"] == %{"terminate" => true}
      assert res["structured_output"]["action_items"] == ["Deploy to prod"]
    end
  end

  describe "JevRouter Plugin" do
    test "routes to planning model initially, and cascades to implementation model after first edit" do
      # Planning phase: no edits yet
      messages_planning = [
        %{"role" => "user", "content" => "Inspect the codebase"},
        %{
          "role" => "assistant",
          "content" => [%{"type" => "tool_call", "name" => "read", "id" => "c1"}]
        },
        %{"role" => "tool", "name" => "read", "content" => "code"}
      ]

      assert JevRouter.determine_phase(messages_planning) == :planning

      {:ok, ctx_planning} =
        JevRouter.before_request(%{messages: messages_planning}, %{
          jev_opts: [planning_model: "gemini-2.5-pro", implementation_model: "gemini-2.5-flash"]
        })

      assert ctx_planning[:model] == "gemini-2.5-pro"
      assert ctx_planning[:jev_phase] == :planning

      # Implementation phase: edit tool has been called
      messages_implementation =
        messages_planning ++
          [
            %{
              "role" => "assistant",
              "content" => [%{"type" => "tool_call", "name" => "edit", "id" => "c2"}]
            },
            %{"role" => "tool", "name" => "edit", "content" => "ok"}
          ]

      assert JevRouter.determine_phase(messages_implementation) == :implementation

      {:ok, ctx_impl} =
        JevRouter.before_request(%{messages: messages_implementation}, %{
          jev_opts: [planning_model: "gemini-2.5-pro", implementation_model: "gemini-2.5-flash"]
        })

      assert ctx_impl[:model] == "gemini-2.5-flash"
      assert ctx_impl[:jev_phase] == :implementation
    end
  end

  describe "Todo Plugin" do
    test "manages checklist actions on durable conversation document" do
      conv = Storage.create_conversation!()
      ctx = %{conversation_id: conv.id}

      # 1. Add todo
      res1 =
        Todo.wrap_tool(
          "todo",
          %{"action" => "add", "text" => "Write tests"},
          fn _ -> %{} end,
          ctx
        )

      assert res1["output"] =~ "Added todo #1"
      assert length(res1["structured_output"]["todos"]) == 1

      # 2. Add second todo
      res2 =
        Todo.wrap_tool(
          "todo",
          %{"action" => "add", "text" => "Run dialyzer"},
          fn _ -> %{} end,
          ctx
        )

      assert length(res2["structured_output"]["todos"]) == 2

      # 3. Toggle todo
      res3 = Todo.wrap_tool("todo", %{"action" => "toggle", "id" => 1}, fn _ -> %{} end, ctx)
      assert res3["output"] =~ "Toggled todo #1 to completed"

      # 4. List todos
      res4 = Todo.wrap_tool("todo", %{"action" => "list"}, fn _ -> %{} end, ctx)
      assert res4["output"] =~ "[x] #1: Write tests"
      assert res4["output"] =~ "[ ] #2: Run dialyzer"

      # 5. Clear completed
      res5 = Todo.wrap_tool("todo", %{"action" => "clear"}, fn _ -> %{} end, ctx)
      assert res5["output"] =~ "Cleared completed todos (remaining: 1)"
      assert length(res5["structured_output"]["todos"]) == 1
    end
  end

  describe "Questionnaire Plugin" do
    @questions [
      %{
        "question" => "Select storage backend",
        "options" => ["(Recommended) SQLite", "PostgreSQL"]
      }
    ]

    test "advertises the ask_question tool once" do
      {:ok, cfg} = Questionnaire.before_agent_start(%{"tools" => []}, %{})
      assert Enum.count(cfg["tools"], &(&1["name"] == "ask_question")) == 1

      {:ok, again} = Questionnaire.before_agent_start(cfg, %{})
      assert Enum.count(again["tools"], &(&1["name"] == "ask_question")) == 1
    end

    test "with no client able to answer, the call fails and never picks an answer itself" do
      res =
        Questionnaire.wrap_tool("ask_question", %{"questions" => @questions}, fn _ -> %{} end, %{
          conversation_id: 987_654
        })

      assert res["is_error"] == true
      assert res["structured_output"]["status"] == "no_interactive_client"
      refute res["output"] =~ "SQLite"
    end

    test "uses preset answers only when every question has one, and labels them" do
      res =
        Questionnaire.wrap_tool("ask_question", %{"questions" => @questions}, fn _ -> %{} end, %{
          questionnaire_answers: %{"Select storage backend" => "PostgreSQL"}
        })

      refute res["is_error"]
      assert res["structured_output"]["source"] == "override"
      assert res["output"] =~ "preset override, not asked): PostgreSQL"
    end
  end

  describe "PromptCustomizer Plugin" do
    test "adapts tool guidance dynamically based on active tools" do
      agent_cfg = %{
        "tools" => [
          %{"name" => "read"},
          %{"name" => "structured_output"}
        ],
        "systemSections" => [%{"id" => "core", "content" => "Base prompt"}]
      }

      {:ok, updated} = PromptCustomizer.prepare_request(agent_cfg, %{})
      guidance = Enum.find(updated["systemSections"], &(&1["id"] == "tool_guidance"))
      assert guidance != nil
      assert guidance["content"] =~ "`read`: Use for file contents"
      assert guidance["content"] =~ "`structured_output`: Emit final machine-readable results"
      refute guidance["content"] =~ "`bash`"
    end
  end

  describe "CustomCompaction Plugin" do
    test "synthesizes structured milestone summary" do
      conv = Storage.create_conversation!()

      e1 =
        Storage.append_entry!(conv.id, "pi.message", %{"role" => "user", "content" => "Fix bug"})

      e2 =
        Storage.append_entry!(conv.id, "pi.message", %{
          "role" => "tool",
          "name" => "edit",
          "arguments" => %{"path" => "lib/app.ex"}
        })

      assert {:compacted, summary, meta} =
               CustomCompaction.before_compact(%{entries: [e1, e2], opts: []}, %{})

      assert summary =~ "## Context Compaction Summary"
      assert summary =~ "- Total conversation turns compressed: 2"
      assert summary =~ "- `lib/app.ex`"
      assert meta["strategy"] == "milestone_distillation"
    end
  end

  describe "Handoff Plugin" do
    test "creates child conversation with distilled prompt and terminates parent turn" do
      parent = Storage.create_conversation!()
      ctx = %{conversation_id: parent.id}

      res =
        Handoff.wrap_tool(
          "handoff",
          %{
            "goal" => "Implement payment webhook",
            "summary" => "Database schemas created in previous session",
            "files" => ["lib/billing.ex"]
          },
          fn _ -> %{} end,
          ctx
        )

      assert res["control"] == %{"terminate" => true}
      child_id = res["structured_output"]["child_conversation_id"]
      assert child_id != nil
      assert child_id != parent.id

      # Verify child conversation was created in storage
      child_conv = SuperPi.Repo.get!(Conversation, child_id)
      assert child_conv.parent_conversation_id == parent.id
    end
  end

  describe "Subagent Plugin" do
    test "advertises the delegate_subagent tool once" do
      {:ok, cfg} = Subagent.before_agent_start(%{"tools" => []}, %{})
      assert Enum.count(cfg["tools"], &(&1["name"] == "delegate_subagent")) == 1

      {:ok, again} = Subagent.before_agent_start(cfg, %{})
      assert Enum.count(again["tools"], &(&1["name"] == "delegate_subagent")) == 1
    end

    test "does not advertise the tool to a subagent at the depth limit" do
      {:ok, cfg} = Subagent.before_agent_start(%{"tools" => [], "subagentDepth" => 1}, %{})
      refute Enum.any?(cfg["tools"], &(&1["name"] == "delegate_subagent"))
    end
  end

  describe "shell plugins through the CommandRunner seam" do
    alias SuperPi.Plugins.Hooks
    alias SuperPi.Testing.CommandRunner, as: FakeRunner

    setup do
      FakeRunner.install!()
      :ok
    end

    test "AutoCommit stages and commits with the scripted git results" do
      FakeRunner.script(["git", "status"], {:ok, %{exit: 0, out: " M a.txt\n"}})
      FakeRunner.script(["git", "diff"], {:ok, %{exit: 1, out: ""}})
      FakeRunner.script(["git", "rev-parse"], {:ok, %{exit: 1, out: ""}})

      ws = Path.join(System.tmp_dir!(), "no_such_ws_#{System.unique_integer([:positive])}")

      assert :accept =
               AutoCommit.after_run(%{last_assistant_text: "did it"}, %{
                 workspace_root: ws,
                 config: [commit_prefix: "[t]"]
               })

      argvs = FakeRunner.argvs()
      assert ["git", "add", "-A"] in argvs
      assert ["git", "commit", "-m", "[t] did it"] in argvs
      assert Enum.all?(FakeRunner.calls(), fn {_, opts} -> opts[:cd] == ws end)
    end

    test "AutoCommit does not commit when git status is clean" do
      FakeRunner.script(["git", "rev-parse"], {:ok, %{exit: 1, out: ""}})
      FakeRunner.script(["git", "status"], {:ok, %{exit: 0, out: ""}})

      assert :accept = AutoCommit.after_run(%{}, %{workspace_root: "/nonexistent-ws", config: []})
      refute Enum.any?(FakeRunner.argvs(), &match?(["git", "commit" | _], &1))
    end

    test "AutoCommit skips a merge that git reports as in progress" do
      FakeRunner.script(["git", "rev-parse"], {:ok, %{exit: 0, out: "abc\n"}})

      assert :accept = AutoCommit.after_run(%{}, %{workspace_root: "/nonexistent-ws", config: []})
      refute ["git", "status", "--porcelain"] in FakeRunner.argvs()
    end

    test "GitCheckpoint creates and stores a stash for a modifying tool" do
      FakeRunner.script(["git", "stash", "create"], {:ok, %{exit: 0, out: "deadbeef\n"}})

      assert :allow =
               GitCheckpoint.before_tool("write", %{}, %{workspace_root: "/nonexistent-ws"})

      assert ["git", "stash", "store", "-m", "SuperPi Checkpoint", "deadbeef"] in FakeRunner.argvs()
    end

    test "GitCheckpoint runs nothing for a read-only tool" do
      assert :allow = GitCheckpoint.before_tool("read", %{}, %{workspace_root: "/nonexistent-ws"})
      assert FakeRunner.calls() == []
    end

    test "InlineBash expands a command from the scripted output" do
      FakeRunner.script(["sh", "-c", "echo 42"], {:ok, %{exit: 0, out: "forty-two\n"}})

      assert {:transform, "n=forty-two", []} =
               InlineBash.on_input("n=!{echo 42}", %{
                 workspace_root: "/ws",
                 config: [timeout_ms: 77]
               })

      assert [{["sh", "-c", "echo 42"], opts}] = FakeRunner.calls()
      assert opts[:cd] == "/ws"
      assert opts[:timeout] == 77
    end

    test "InlineBash reports a failing exit code and a timeout" do
      FakeRunner.script(["sh", "-c", "bad"], {:ok, %{exit: 3, out: "oops"}})
      FakeRunner.script(["sh", "-c", "slow"], {:error, :timeout})

      assert {:transform, out, []} =
               InlineBash.on_input("!{bad} !{slow}", %{workspace_root: "/ws"})

      assert out =~ "[Command 'bad' failed with code 3: oops]"
      assert out =~ "[Command 'slow' timed out after 15000ms]"
    end

    test "Hooks maps runner results to hook results" do
      handler = %{"command" => "my-hook", "timeout" => 4}
      FakeRunner.script(:any, {:ok, %{exit: 0, out: ~s({"decision":"allow"})}})

      assert {:ok, %{"decision" => "allow"}} = Hooks.run_hook_command(handler, %{"a" => 1}, "/ws")

      assert [{["sh" | _] = argv, opts}] = FakeRunner.calls()
      assert List.last(argv) =~ "my-hook"
      assert opts[:cd] == "/ws"
      assert opts[:timeout] == 4_000
      assert {"SUPER_PI_HOOK_IN", _} = List.keyfind(opts[:env], "SUPER_PI_HOOK_IN", 0)
      assert opts[:stderr] == :inherit

      FakeRunner.script(:any, {:ok, %{exit: 2, out: ""}})
      assert {:error, {:exit_code, 2}} = Hooks.run_hook_command(handler, %{}, "/ws")

      FakeRunner.script(:any, {:error, :timeout})
      assert {:error, :hook_timeout} = Hooks.run_hook_command(handler, %{}, "/ws")
    end

    test "a blocked command parks the caller until it is released" do
      FakeRunner.script(["sh", "-c", "wait"], :block)
      test_pid = self()

      task =
        Task.async(fn ->
          send(test_pid, :started)
          InlineBash.on_input("!{wait}", %{workspace_root: "/ws"})
        end)

      assert_receive {:command_blocked, ["sh", "-c", "wait"]}
      assert Task.yield(task, 0) == nil

      FakeRunner.release({:ok, %{exit: 0, out: "done"}})
      assert {:transform, "done", []} = Task.await(task)
    end
  end

  describe "R4: shell hooks run inside the machine process" do
    alias SuperPi.Conversation.Machine
    alias SuperPi.Testing.CommandRunner, as: FakeRunner
    alias SuperPi.TestSupport.Faults
    alias SuperPi.Testing.Wait

    setup do
      FakeRunner.install!()
      Process.flag(:trap_exit, true)

      # ExUnit stops the supervised fake before `on_exit` runs, so a release can find it gone.
      on_exit(fn -> if Process.whereis(FakeRunner), do: FakeRunner.release() end)
      :ok
    end

    # Starts a machine with `plugin` and submits `text` in a task. The fake runner parks the first
    # command of the plugin, so the machine is inside that hook until the test releases it.
    defp park_in_hook(plugin, blocked_argv, text, responder) do
      FakeRunner.script(blocked_argv, :block)
      conv = Storage.create_conversation!()

      {:ok, pid} =
        Machine.start_link(
          conversation_id: conv.id,
          extensions: [plugin],
          llm_responder: responder,
          tool_executor: &Faults.plain_tool_executor/3
        )

      submit = Task.async(fn -> Machine.safe_submit(pid, text, timeout: 20_000) end)
      assert_receive {:command_blocked, ^blocked_argv}, 5_000
      {pid, submit}
    end

    defp text_responder, do: fn _payload, _ctx -> {:ok, Faults.text_msg("done")} end

    for {hook, plugin, argv, text} <- [
          {:before_tool, GitCheckpoint, ["git", "stash", "create"], "go"},
          {:on_input, InlineBash, ["sh", "-c", "wait"], "run !{wait}"},
          {:after_run, AutoCommit, ["git", "rev-parse", "-q", "--verify", "MERGE_HEAD"], "go"}
        ] do
      test "R4: get_state is served while a #{hook} hook runs a command" do
        responder =
          if unquote(hook) == :before_tool,
            do: Faults.tool_then_text_responder("bash", %{}, "done"),
            else: text_responder()

        {pid, submit} = park_in_hook(unquote(plugin), unquote(argv), unquote(text), responder)

        probe = Task.async(fn -> Machine.get_state(pid) end)
        reply = Task.yield(probe, 1_000)
        Task.shutdown(probe, :brutal_kill)

        FakeRunner.release()
        Task.await(submit, 10_000)

        assert match?({:ok, {_state, _data}}, reply),
               "R4: #{unquote(hook)} of #{inspect(unquote(plugin))} runs its command inside the " <>
                 "machine process, so get_state did not answer within 1 s"
      end
    end

    # {hook, plugin, blocked argv, input text, machine state while the hook runs}
    @r4_hooks [
      {:before_tool, GitCheckpoint, ["git", "stash", "create"], "go", :executing_tools},
      {:on_input, InlineBash, ["sh", "-c", "wait"], "run !{wait}", :handling_input},
      {:after_run, AutoCommit, ["git", "rev-parse", "-q", "--verify", "MERGE_HEAD"], "go",
       :settling_run}
    ]

    for {hook, plugin, argv, text, hook_state} <- @r4_hooks do
      test "R4: get_state and cancel answer within 100 ms while a #{hook} hook runs" do
        responder =
          if unquote(hook) == :before_tool,
            do: Faults.tool_then_text_responder("bash", %{}, "done"),
            else: text_responder()

        {pid, submit} = park_in_hook(unquote(plugin), unquote(argv), unquote(text), responder)

        {micros, reply} = :timer.tc(fn -> Machine.get_state(pid) end)
        assert {unquote(hook_state), %{active_hook: %{task: %Task{pid: hook_pid}}}} = reply
        assert micros < 100_000, "get_state took #{div(micros, 1000)} ms"
        assert Process.alive?(hook_pid)

        Machine.cancel(pid)
        assert {:ok, {:error, :cancelled}} = Task.yield(submit, 100)

        # The cancel stopped the hook task, and the machine is free for the next turn.
        Wait.await_down(hook_pid)
        assert {:idle, %{active_hook: nil}} = Machine.get_state(pid)
        FakeRunner.release()
      end
    end

    test "R4: a steer is answered within 100 ms while a before_tool hook runs a command" do
      {pid, submit} =
        park_in_hook(
          GitCheckpoint,
          ["git", "stash", "create"],
          "go",
          Faults.tool_then_text_responder("bash", %{}, "done")
        )

      {micros, reply} =
        :timer.tc(fn -> Machine.submit(pid, "change course", mode: :steer, timeout: 1_000) end)

      assert reply == {:ok, :steered}
      assert micros < 100_000, "the steer took #{div(micros, 1000)} ms"

      FakeRunner.release()
      assert {:ok, _message} = Task.await(submit, 10_000)
    end

    test "R4: a hook that raises in its task fails the turn and the machine stays up" do
      conv = Storage.create_conversation!()

      {:ok, pid} =
        Machine.start_link(
          conversation_id: conv.id,
          extensions: [Faults.RaiseBeforeTool],
          llm_responder: Faults.tool_then_text_responder("bash", %{}, "done"),
          tool_executor: &Faults.plain_tool_executor/3
        )

      assert {:error, reason} = Machine.safe_submit(pid, "go", timeout: 10_000)
      assert inspect(reason) =~ "before_tool"
      assert {:idle, %{active_hook: nil}} = Machine.get_state(pid)
    end

    test "R4: cancel ends a turn that waits in a before_tool command" do
      {pid, submit} =
        park_in_hook(
          GitCheckpoint,
          ["git", "stash", "create"],
          "go",
          Faults.tool_then_text_responder("bash", %{}, "done")
        )

      Machine.cancel(pid)
      reply = Task.yield(submit, 1_000)

      FakeRunner.release()
      Task.shutdown(submit, :brutal_kill)

      assert reply == {:ok, {:error, :cancelled}},
             "R4: the machine handles cancel only after the before_tool hook returns, so the " <>
               "submit caller did not get {:error, :cancelled} within 1 s (got #{inspect(reply)})"
    end
  end

  describe "Declarative Showcase Harnesses" do
    test "SuperPi.Harness.Code resolves all composed plugins with options" do
      exts = SuperPi.Harness.Code.extensions()

      mods =
        Enum.map(exts, fn
          {m, _} -> m
          m -> m
        end)

      for mod <- [
            SuperPi.Plugins.Permissions,
            ProtectedPaths,
            ConfirmDestructive,
            GitCheckpoint,
            AutoCommit,
            JevRouter,
            Todo,
            PromptCustomizer,
            SuperPi.Plugins.TranscriptLogger
          ] do
        assert mod in mods
      end

      assert {ConfirmDestructive, cd_opts} = Enum.find(exts, &match?({ConfirmDestructive, _}, &1))
      assert "bash" in cd_opts[:tools]
      # Auto-commit ships off: a showcase agent must not commit unasked.
      assert {AutoCommit, [commit_prefix: "[super-pi]", enabled: false]} in exts

      defaults = SuperPi.Harness.Code.agent_defaults()
      assert defaults["effort"] == "high"
      assert defaults["executionMode"] == "plan"
      assert defaults["profile"] == "ask"
      assert defaults["maxExecutionMode"] == "auto"
    end

    test "SuperPi.Harness.Assistant composes the interactive plugins and no shell expansion" do
      exts = SuperPi.Harness.Assistant.extensions()

      mods =
        Enum.map(exts, fn
          {m, _} -> m
          m -> m
        end)

      for mod <- [
            Questionnaire,
            StructuredOutput,
            Handoff,
            Subagent,
            CustomCompaction,
            Todo,
            SuperPi.Plugins.Permissions
          ] do
        assert mod in mods
      end

      refute InlineBash in mods
      assert {Subagent, [timeout_ms: 30_000]} in exts

      defaults = SuperPi.Harness.Assistant.agent_defaults()
      assert defaults["effort"] == "medium"
      assert defaults["executionMode"] == "accept-edits"
      assert defaults["maxExecutionMode"] == "accept-edits"
      assert defaults["workspace"] == %{"kind" => "none"}
    end

    test "SuperPi.Harness.resolve maps the ids of earlier releases to their successors" do
      assert SuperPi.Harness.resolve("super-pi-auto") == SuperPi.Harness.Code
      assert SuperPi.Harness.resolve("super-pi-workspace") == SuperPi.Harness.Code
      assert SuperPi.Harness.resolve("super-pi-interactive") == SuperPi.Harness.Assistant
      assert SuperPi.Harness.resolve("super-pi-fast") == SuperPi.Harness.Assistant
      assert SuperPi.Harness.resolve("auto") == SuperPi.Harness.Code
      assert SuperPi.Harness.resolve("interactive") == SuperPi.Harness.Assistant
    end
  end

  describe "Plugin Configuration Injection via Extension Pipeline" do
    test "ProtectedPaths respects custom patterns passed via ctx[:config]" do
      # Normal path allowed by default
      assert ProtectedPaths.before_tool("write", %{"path" => "lib/custom.secret"}, %{}) == :allow

      # Blocked when custom pattern configured in ctx[:config]
      ctx = %{config: [patterns: [~r/\.secret$/]]}

      assert {:block, msg} =
               ProtectedPaths.before_tool("write", %{"path" => "lib/custom.secret"}, ctx)

      assert msg =~ "path 'lib/custom.secret' is protected"
    end

    test "SuperPi.Extension pipeline runner injects plugin options into ctx[:config]" do
      configured_ext = {ProtectedPaths, [patterns: [~r/locked_file\.txt$/]]}

      # Run before_tool through extension pipeline
      result =
        SuperPi.Extension.run_before_tool(
          [configured_ext],
          "write",
          %{"path" => "locked_file.txt"},
          %{}
        )

      assert {:block, msg} = result
      assert msg =~ "path 'locked_file.txt' is protected"

      # Verify clean path is allowed
      assert {:allow, %{"path" => "normal.txt"}} =
               SuperPi.Extension.run_before_tool(
                 [configured_ext],
                 "write",
                 %{"path" => "normal.txt"},
                 %{}
               )
    end

    test "JevRouter respects custom planning and implementation models via ctx[:config]" do
      ctx = %{
        config: [planning_model: "test-pro-model", implementation_model: "test-flash-model"]
      }

      # In planning phase
      assert {:ok, derived} = JevRouter.before_request(%{messages: []}, ctx)
      assert derived[:model] == "test-pro-model"
      assert derived[:jev_phase] == :planning

      # In implementation phase (after write tool call)
      edit_msg = %{
        "role" => "assistant",
        "content" => [%{"type" => "tool_call", "name" => "write"}]
      }

      assert {:ok, derived_impl} = JevRouter.before_request(%{messages: [edit_msg]}, ctx)
      assert derived_impl[:model] == "test-flash-model"
      assert derived_impl[:jev_phase] == :implementation
    end
  end

  describe "plugin resolution" do
    test "resolve/1 returns nil for a harness module (it exports id/0 but is not a plugin)" do
      assert Plugins.resolve(SuperPi.Harness.Code) == nil
      assert Plugins.resolve(SuperPi.Harness.Planner) == nil
    end

    test "a harness module string resolves; a removed shim module does not" do
      assert Harness.harness?("SuperPi.Harness.Code")
      refute Harness.harness?("SuperPi.Harness.Default")
      refute Harness.harness?("SuperPi.Harness.NoSuchThing")
    end

    # UNSURE: uniq_by keeps the first entry, so a bare module listed before its configured
    # {module, opts} twin silently discards the configuration. Intent may be "first wins".
    test "resolve_all/1 keeps the configured entry when a module is listed bare and with opts" do
      result = Plugins.resolve_all([Plugins.Todo, {Plugins.Todo, [some: :opt]}])

      assert {Plugins.Todo, [some: :opt]} in result,
             "configured opts dropped: #{inspect(result)}"
    end
  end

  defp attempt(fun) do
    {:ok, fun.()}
  rescue
    e -> {:raised, e}
  end

  describe "before_agent_start with \"tools\" => nil" do
    plugins = [
      SuperPi.Plugins.Handoff,
      SuperPi.Plugins.Questionnaire,
      SuperPi.Plugins.PromptCustomizer,
      SuperPi.Plugins.Subagent,
      SuperPi.Plugins.StructuredOutput,
      SuperPi.Plugins.Todo
    ]

    for plugin <- plugins do
      test "#{inspect(plugin)} tolerates a nil tools list" do
        assert {:ok, {:ok, _cfg}} =
                 attempt(fn -> unquote(plugin).before_agent_start(%{"tools" => nil}, %{}) end)
      end
    end
  end

  describe "plugins accept a config map" do
    test "ProtectedPaths" do
      assert :allow = ProtectedPaths.before_tool("write", %{"path" => "a.txt"}, %{config: %{}})
    end

    test "ConfirmDestructive" do
      assert :allow = ConfirmDestructive.before_tool("bash", %{"command" => "ls"}, %{config: %{}})
    end

    test "InlineBash" do
      assert {:transform, out, []} =
               InlineBash.on_input("x !{echo hi}", %{config: %{timeout_ms: 2_000}})

      assert out =~ "hi"
    end

    test "Subagent" do
      res =
        Subagent.wrap_tool(
          "delegate_subagent",
          %{"role" => "scout", "prompt" => "look"},
          fn _ -> %{} end,
          %{
            config: %{timeout_ms: 2_000}
          }
        )

      assert is_map(res)
    end
  end

  describe "malformed tool arguments" do
    setup do
      conv = SuperPi.Durable.Storage.create_conversation!()
      %{ctx: %{conversation_id: conv.id}}
    end

    test "Questionnaire with a string instead of a list of questions", %{ctx: ctx} do
      assert is_map(
               Questionnaire.wrap_tool(
                 "ask_question",
                 %{"questions" => "oops"},
                 fn _ -> %{} end,
                 ctx
               )
             )
    end

    test "Questionnaire with a question entry that is not a map", %{ctx: ctx} do
      assert is_map(
               Questionnaire.wrap_tool(
                 "ask_question",
                 %{"questions" => ["just text"]},
                 fn _ -> %{} end,
                 ctx
               )
             )
    end

    test "Questionnaire with options that are not a list", %{ctx: ctx} do
      args = %{"questions" => [%{"question" => "q?", "options" => "yes"}]}
      assert is_map(Questionnaire.wrap_tool("ask_question", args, fn _ -> %{} end, ctx))
    end

    test "Handoff with files as a string", %{ctx: ctx} do
      args = %{"goal" => "g", "summary" => "s", "files" => "a.ex"}
      assert is_map(Handoff.wrap_tool("handoff", args, fn _ -> %{} end, ctx))
    end

    test "Todo with args that are not a map", %{ctx: ctx} do
      assert is_map(Todo.wrap_tool("todo", "oops", fn _ -> %{} end, ctx))
    end

    test "Todo toggling an unknown id reports an error", %{ctx: ctx} do
      res = Todo.wrap_tool("todo", %{"action" => "toggle", "id" => 999}, fn _ -> %{} end, ctx)
      assert res["is_error"] == true, "toggle of a missing id reported success: #{inspect(res)}"
    end
  end
end
