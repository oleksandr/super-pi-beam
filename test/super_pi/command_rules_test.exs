defmodule SuperPi.CommandRulesTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias SuperPi.CommandRules
  alias SuperPi.Plugins.Permissions

  @chain "git status --short --branch && git fetch origin && git log --oneline --max-count=5 HEAD && git log --oneline HEAD..origin/main"
  @prefixes [["git", "status"], ["git", "fetch"], ["git", "log"]]

  test "the requested Git chain is covered by all of its approved commands" do
    assert CommandRules.matches?(@chain, @prefixes)

    assert Permissions.command_allowed?(@chain, [
             "command(git status)",
             "command(git fetch)",
             "command(git log)"
           ])

    assert CommandRules.matches?(@chain, [["git", "log"]], [
             "command(git status)",
             "command(git fetch)"
           ])

    for missing <- @prefixes do
      refute CommandRules.matches?(@chain, @prefixes -- [missing])
    end
  end

  describe "save lock" do
    setup do
      dir = Path.join(System.tmp_dir!(), "rules_lock_#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf(dir) end)
      agent = %{"appDataDir" => dir}
      %{agent: agent, lock: CommandRules.path(agent) <> ".lock"}
    end

    test "a lock directory older than 30 s is broken and the rule is saved", %{
      agent: agent,
      lock: lock
    } do
      File.mkdir!(lock)
      File.touch!(lock, System.os_time(:second) - 60)

      assert :ok = CommandRules.save(agent, [["make", "test"]])
      assert CommandRules.load(agent) == [["make", "test"]]
      refute File.exists?(lock)
    end

    test "a fresh lock directory still blocks the save", %{agent: agent, lock: lock} do
      File.mkdir!(lock)

      assert {:error, message} = CommandRules.save(agent, [["make", "test"]])
      assert message =~ "busy"
      assert File.dir?(lock)
      assert CommandRules.load(agent) == []
    end
  end

  test "every position in a chain is checked and prefixes match whole words" do
    for command <- [
          "git push && git status",
          "git status && git push && git log",
          "git status && git push",
          "git status && git logfile",
          "git status && /usr/bin/git log",
          "git status && cd .. && git log"
        ] do
      refute CommandRules.matches?(command, @prefixes), command
    end

    assert CommandRules.matches?("git status&&git log", @prefixes)
    assert CommandRules.matches?(" \tgit status \t && \tgit log ", @prefixes)

    refute CommandRules.matches?("git status && git fetch other", [
             ["git", "status"],
             ["git", "fetch", "origin"]
           ])
  end

  test "quotes preserve argument boundaries, empty arguments and literal ampersands" do
    assert {:ok, [["git", "log", "--format=a && b", "", "HEAD"], ["git", "status"]]} =
             CommandRules.commands("git log --format='a && b' \"\" 'HE'AD && git status")

    assert {:ok, [["git", "log", "--format=a&b"], ["git", "status"]]} =
             CommandRules.commands("git log \"--format=a&b\" && git status")

    assert CommandRules.matches?("git log --format='a && b' && git status", @prefixes)
    refute CommandRules.matches?("'git log' && git status", @prefixes)
    refute CommandRules.matches?("git '' status && git log", @prefixes)
    assert :error = CommandRules.words("git log && git status")
  end

  test "unsupported shell syntax and malformed chains never inherit prefix approvals" do
    for command <- [
          "",
          " ",
          "&& git log",
          "git log &&",
          "git log && && git status",
          "git log &&& git status",
          "git log & git status",
          "git log &",
          "git log || git status",
          "git log; git status",
          "git log | git status",
          "git log > output",
          "git log 2>&1 && git status",
          "git log < input",
          "git log $(git status)",
          "git log `git status`",
          "git log $ARGS",
          "git log --format=\"$ARGS\" && git status",
          "git log && X=1 git status",
          "git log && git status\nother",
          "git log && git status\rmore",
          "git log \\ && git status",
          "git log && (git status)",
          "git log * && git status",
          "git log ? && git status",
          "git log {a,b} && git status",
          "git log ~/file && git status",
          "git log # comment && git status",
          "git log 'bad && git status",
          "git log \"bad && git status",
          "git log && ''",
          "git log && git status" <> <<0>>,
          "git log " <> <<255>>
        ] do
      refute CommandRules.matches?(command, @prefixes), command

      refute Permissions.command_allowed?(command, ["command(git log)", "command(git status)"]),
             command
    end
  end

  test "exact whole-command approvals are preserved without becoming script prefixes" do
    approved = "git log --oneline | head -5"
    rules = ["command(#{approved})"]
    assert Permissions.command_allowed?(approved, rules)
    refute Permissions.command_allowed?(approved <> " && git fetch origin", rules)
    refute CommandRules.matches?(approved <> " && git status", @prefixes, rules)
    refute Permissions.command_allowed?("git log", ["command(git log", "command()", 42])
    refute CommandRules.matches?(nil, @prefixes)
    refute CommandRules.matches?(@chain, nil)
  end

  test "deny rules apply to every segment, including commands spelled with quotes" do
    agent = %{"executionMode" => "accept-edits"}

    settings = %{
      "permissions" => %{"commandPrefixes" => @prefixes, "deny" => ["command(git fetch)"]}
    }

    for command <- [@chain, "git status && git f''etch origin", "git 'fetch' origin && git log"] do
      assert {:block, reason} =
               Permissions.evaluate("bash", %{"command" => command}, agent, settings)

      assert reason =~ "permissions.deny"
    end

    assert :allow =
             Permissions.evaluate(
               "bash",
               %{"command" => "git status && git log"},
               agent,
               settings
             )
  end

  test "Ask and Plan cannot execute an approved chain" do
    settings = %{"permissions" => %{"commandPrefixes" => @prefixes}}

    for mode <- ~w(ask plan) do
      assert {:block, _} =
               Permissions.evaluate(
                 "bash",
                 %{"command" => @chain},
                 %{"executionMode" => "plan", "sessionMode" => mode},
                 settings
               )
    end

    assert :allow =
             Permissions.evaluate(
               "bash",
               %{"command" => @chain},
               %{"executionMode" => "accept-edits"},
               settings
             )
  end

  property "removing any distinct command's approval prevents approval of the chain" do
    check all(
            commands <-
              uniq_list_of(string(:alphanumeric, min_length: 1, max_length: 12),
                min_length: 2,
                max_length: 8
              )
          ) do
      prefixes = Enum.map(commands, &["cmd_" <> &1])
      chain = Enum.map_join(prefixes, " && ", &(hd(&1) <> " --arg 'two words'"))
      assert CommandRules.matches?(chain, prefixes)
      for prefix <- prefixes, do: refute(CommandRules.matches?(chain, prefixes -- [prefix]))
    end
  end

  describe "differential check against a real shell" do
    # `p` and `f` stand for any command. Each call appends one record (marker, name, argv
    # words) to $PROBE_LOG, so pipelines and background jobs leave evidence too. `f` fails, so
    # `f || p` runs both. One long-lived shell runs every case in a subshell, and reads the case
    # with builtins: an exec of the shell or of `cat` costs about 25 ms per case here and breaks
    # the time budget.
    @loop """
    m=$(printf '\\001')
    nl='
    '
    p() { printf '%s\\0' "${m}p" "$@" >> "$PROBE_LOG"; }
    f() { printf '%s\\0' "${m}f" "$@" >> "$PROBE_LOG"; return 1; }
    while read -r _go; do
      cmd=
      while IFS= read -r line || [ -n "$line" ]; do cmd="$cmd$line$nl"; done < "$PROBE_CMD"
      ( eval "$cmd"; wait ) </dev/null >/dev/null 2>&1
      echo done
    done
    """

    setup do
      dir =
        Path.join(System.tmp_dir!(), "command_rules_probe_#{System.unique_integer([:positive])}")

      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf(dir) end)

      port =
        Port.open({:spawn_executable, "/bin/sh"}, [
          :binary,
          args: ["-c", @loop],
          cd: dir,
          env: [
            {~c"PROBE_LOG", String.to_charlist(Path.join(dir, "log"))},
            {~c"PROBE_CMD", String.to_charlist(Path.join(dir, "cmd"))}
          ]
        ])

      %{probe: %{port: port, dir: dir}}
    end

    # Runs `command` in the real shell and returns the argv of every probe call, in log order.
    defp shell_argvs(command, %{port: port, dir: dir}) do
      log = Path.join(dir, "log")
      File.rm(log)
      File.write!(Path.join(dir, "cmd"), command)
      Port.command(port, "go\n")

      receive do
        {^port, {:data, "done\n"}} -> :ok
      after
        5_000 -> flunk("shell did not finish #{inspect(command)}")
      end

      records =
        case File.read(log) do
          {:ok, data} -> data |> String.split(<<0>>) |> Enum.drop(-1)
          {:error, :enoent} -> []
        end

      records
      |> Enum.chunk_while(
        nil,
        fn
          <<1, name::binary>>, nil -> {:cont, [name]}
          <<1, name::binary>>, acc -> {:cont, Enum.reverse(acc), [name]}
          word, acc -> {:cont, [word | acc]}
        end,
        fn
          nil -> {:cont, nil}
          acc -> {:cont, Enum.reverse(acc), nil}
        end
      )
    end

    @plain ~w(a b c p q 1 = - . / : , @ % + _ é)
    @metachars ["|", ";", "<", ">", "*", "?", "$", "`", "\\", "(", "{", "~", "#", "!"]

    defp piece_gen do
      plain = StreamData.member_of(@plain)
      glue = StreamData.member_of([" ", "\t", "&", "&&"])
      meta = StreamData.member_of(@metachars)

      content = fn other_quote ->
        [{8, plain}, {3, glue}, {2, StreamData.constant(other_quote)}, {1, meta}]
        |> StreamData.frequency()
        |> StreamData.list_of(max_length: 5)
        |> StreamData.map(&Enum.join/1)
      end

      StreamData.one_of([
        plain |> StreamData.list_of(min_length: 1, max_length: 4) |> StreamData.map(&Enum.join/1),
        StreamData.map(content.("\""), &("'" <> &1 <> "'")),
        StreamData.map(content.("'"), &("\"" <> &1 <> "\""))
      ])
    end

    defp arg_gen do
      piece_gen()
      |> StreamData.list_of(min_length: 1, max_length: 3)
      |> StreamData.map(&Enum.join/1)
    end

    defp segment_gen do
      {StreamData.member_of([" ", "\t", "  "]), arg_gen()}
      |> StreamData.list_of(max_length: 4)
      |> StreamData.map(fn args ->
        "p" <> Enum.map_join(args, fn {sep, arg} -> sep <> arg end)
      end)
    end

    defp chain_gen do
      glue = StreamData.member_of(["&&", " && ", "&& ", " &&", "\t&&\t"])

      StreamData.bind(
        StreamData.list_of(segment_gen(), min_length: 1, max_length: 3),
        fn segments ->
          glues = StreamData.list_of(glue, length: length(segments) - 1)

          StreamData.map(
            {StreamData.member_of(["", " ", "\t"]), glues, StreamData.member_of(["", " "])},
            fn {lead, glues, trail} ->
              body =
                segments
                |> Enum.zip([nil | glues])
                |> Enum.map_join(fn {seg, g} -> (g || "") <> seg end)

              lead <> body <> trail
            end
          )
        end
      )
    end

    @edit_chars @plain ++ @metachars ++ [" ", "\t", "'", "\"", "&", "&&", "\n", "\r", <<0>>]

    defp mutated_gen do
      edit =
        {StreamData.integer(0..500), StreamData.member_of(@edit_chars),
         StreamData.member_of([:insert, :delete, :replace])}

      StreamData.map(
        {chain_gen(), StreamData.list_of(edit, min_length: 1, max_length: 3)},
        fn {chain, edits} ->
          Enum.reduce(edits, chain, fn {at, char, kind}, text ->
            graphemes = String.graphemes(text)
            at = rem(at, length(graphemes) + 1)
            {head, tail} = Enum.split(graphemes, at)

            case kind do
              :insert -> head ++ [char | tail]
              :delete -> head ++ Enum.drop(tail, 1)
              :replace -> head ++ [char | Enum.drop(tail, 1)]
            end
            |> Enum.join()
          end)
        end
      )
    end

    # A mutation can rename the command word, and the shell cannot run a command that does
    # not exist. Such strings are counted as skipped, not compared.
    defp check_differential(command, dir, counters) do
      case CommandRules.commands(command) do
        {:ok, argvs} ->
          if Enum.all?(argvs, &match?(["p" | _], &1)) do
            :counters.add(counters, 1, 1)

            assert shell_argvs(command, dir) == argvs,
                   "parser and shell disagree on #{inspect(command)}"
          else
            :counters.add(counters, 3, 1)
          end

        :error ->
          :counters.add(counters, 2, 1)
      end
    end

    property "an accepted chain gives the argv the shell gives, command for command", ctx do
      counters = :counters.new(3, [])

      check all(command <- chain_gen(), max_runs: 500) do
        check_differential(command, ctx.probe, counters)
      end

      # A refusal-only run would pass vacuously.
      assert :counters.get(counters, 1) >= 200
    end

    property "a mutated chain is refused or still matches the shell", ctx do
      counters = :counters.new(3, [])

      check all(command <- mutated_gen(), max_runs: 500) do
        check_differential(command, ctx.probe, counters)
      end

      assert :counters.get(counters, 1) >= 20
      assert :counters.get(counters, 2) >= 100
    end

    property "a string the shell runs as several commands without && is refused", ctx do
      separators = [
        {";", "p"},
        {"\n", "p"},
        {"&", "p"},
        {"|", "p"},
        {"||", "f"}
      ]

      word = StreamData.string(Enum.map(~c"abc123", & &1), min_length: 1, max_length: 4)

      check all(
              {separator, first} <- StreamData.member_of(separators),
              pad <- StreamData.member_of(["", " "]),
              a <- word,
              b <- word,
              max_runs: 500
            ) do
        command = "#{first} #{a}#{pad}#{separator}#{pad}p #{b}"
        assert length(shell_argvs(command, ctx.probe)) >= 2, command
        assert :error = CommandRules.commands(command), command
        refute CommandRules.matches?(command, [["p"], ["f"]]), command
      end
    end
  end
end
