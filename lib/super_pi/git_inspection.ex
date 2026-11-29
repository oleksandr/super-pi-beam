defmodule SuperPi.GitInspection do
  @moduledoc "Read-only Git inspection with literal arguments and disabled external helpers."

  # `gpg.*.program` is read from the repository config. `%G?` in a format would run it.
  @common ~w(--no-pager --no-optional-locks -c core.fsmonitor=false -c core.untrackedCache=false -c log.showSignature=false -c gpg.program=false -c gpg.openpgp.program=false -c gpg.x509.program=false -c gpg.ssh.program=false)
  @status ~w(-s --short -b --branch --show-stash --porcelain -z --null --ignored --untracked-files)
  @diff ~w(-p --patch --stat --numstat --shortstat --name-only --name-status --summary --cached --staged --check --raw --no-renames --no-color --color=never --word-diff --word-diff=plain --word-diff=porcelain --ignore-space-change --ignore-all-space --ignore-blank-lines)
  @log ~w(--oneline --stat --numstat --shortstat --name-only --name-status --summary --graph --decorate --no-decorate --all --branches --tags --remotes --first-parent --no-merges --merges --reverse --date-order --topo-order --follow -p --patch --no-color --color=never)

  def spec do
    %{
      "name" => "git_inspect",
      "description" =>
        "Inspect Git status, log or diff without edits or shell execution. Use in Plan for code review. Approvals use the git_inspect namespace (request_command_approval with namespace=git_inspect). They apply only to this tool and never approve bash. Only read-only flags are supported; external diff/textconv helpers, filter drivers and pagers are disabled. Words before `--` must be revisions that exist (a, a..b, a...b, rev:path); pass file paths after `--`, relative to the repository.",
      "effects" => ["read"],
      "parameters" => %{
        "type" => "object",
        "properties" => %{
          "operation" => %{"type" => "string", "enum" => ["status", "log", "diff"]},
          "args" => %{
            "type" => "array",
            "items" => %{"type" => "string"},
            "description" =>
              "Literal arguments, e.g. [\"--oneline\", \"-n\", \"20\"] or [\"main...HEAD\", \"--stat\"]. No shell syntax."
          },
          "cd" => %{
            "type" => "string",
            "description" => "Repository directory (defaults to workspace)"
          }
        },
        "required" => ["operation"]
      }
    }
  end

  def argv(args) do
    operation = args["operation"]
    words = Map.get(args, "args", [])

    if operation in ["status", "log", "diff"] and is_list(words) and length(words) <= 100 and
         Enum.all?(
           words,
           &(is_binary(&1) and byte_size(&1) <= 4096 and
               not String.contains?(&1, [<<0>>, "\n", "\r"]))
         ) and
         valid_args?(operation, words) do
      {:ok, ["git", operation | words]}
    else
      {:error,
       "git_inspect supports only read-only status/log/diff arguments. No output files, external helpers, shell syntax or --no-index. Revisions must not contain '..' path segments or start with '/'. Pass file paths after '--'."}
    end
  end

  def command(args) do
    case argv(args) do
      {:ok, words} -> Enum.map_join(words, " ", &quote_word/1)
      {:error, _} -> "git_inspect (invalid arguments)"
    end
  end

  def execute(args, env, cd) do
    with {:ok, ["git", operation | words]} <- argv(args),
         {options, paths} = split_paths(words),
         :ok <- require_work_tree(operation, env, cd),
         :ok <- resolve_revisions(operation, options, env, cd),
         {:ok, overrides} <- filter_overrides(operation, env, cd) do
      protections = if operation == "status", do: [], else: ["--no-ext-diff", "--no-textconv"]
      # An explicit `--` makes every later word a path, so git never guesses between a revision
      # and a file (the guess is how `diff a b` fell back to `--no-index`).
      argv = @common ++ overrides ++ [operation] ++ protections ++ options ++ ["--" | paths]

      case env.exec_command("git", argv, cd: cd) do
        {:ok, %{exit_code: code, output: output, spilled_path: spilled}} ->
          %{
            "is_error" => code != 0,
            "output" => output,
            "structured_output" => %{"exit_code" => code},
            "details" => %{"spilled_path" => spilled}
          }

        {:error, reason} ->
          error(inspect(reason))
      end
    else
      {:error, reason} -> error(reason)
    end
  end

  defp split_paths(words) do
    case Enum.split_while(words, &(&1 != "--")) do
      {options, ["--" | paths]} -> {options, paths}
      {options, []} -> {options, []}
    end
  end

  # Outside a repository `git diff a b` compares two files on disk (implicit `--no-index`).
  defp require_work_tree("diff", env, cd) do
    case git(env, cd, ["rev-parse", "--is-inside-work-tree"]) do
      {:ok, 0, output} ->
        if String.trim(output) == "true", do: :ok, else: not_in_work_tree()

      _ ->
        not_in_work_tree()
    end
  end

  defp require_work_tree(_, _, _), do: :ok

  defp not_in_work_tree, do: {:error, "git_inspect diff needs a Git work tree."}

  defp resolve_revisions("status", _, _, _), do: :ok

  defp resolve_revisions(operation, options, env, cd) do
    options
    |> revision_args(operation)
    |> Enum.flat_map(&revision_targets/1)
    |> Enum.reduce_while(:ok, fn target, :ok ->
      case git(env, cd, ["rev-parse", "--verify", "--quiet", "--end-of-options", target]) do
        {:ok, 0, _} ->
          {:cont, :ok}

        _ ->
          {:halt,
           {:error,
            "git_inspect: '#{target}' is not a revision in this repository. Pass file paths after '--'."}}
      end
    end)
  end

  # The non-flag words before `--`, skipping the numbers that belong to `-n`, `--skip` and
  # `--max-count`.
  defp revision_args(options, operation), do: revision_args(options, operation, [])
  defp revision_args([], _, acc), do: Enum.reverse(acc)

  defp revision_args([flag, _n | rest], "log", acc) when flag in ["-n", "--max-count", "--skip"],
    do: revision_args(rest, "log", acc)

  defp revision_args(["-" <> _ | rest], operation, acc), do: revision_args(rest, operation, acc)

  defp revision_args([arg | rest], operation, acc),
    do: revision_args(rest, operation, [arg | acc])

  # `a..b` and `a...b` name two revisions (an empty side means HEAD). `rev:path` names one object.
  defp revision_targets(arg) do
    if String.contains?(arg, ":") do
      [arg]
    else
      arg
      |> String.split(["...", ".."])
      |> Enum.reject(&(&1 == ""))
      |> Enum.map(&(&1 <> "^{object}"))
    end
  end

  # `git config` merges system, global, local and included files. A `clean` or `process` driver
  # runs a program whenever `status` or `diff` hashes a work-tree file. Emptying both disables
  # it, and `required=false` stops git from failing the command because the driver is gone.
  defp filter_overrides(operation, env, cd) when operation in ["status", "diff"] do
    case git(env, cd, ["config", "--null", "--get-regexp", "^filter\\."]) do
      {:ok, 1, _} ->
        {:ok, []}

      {:ok, 0, output} ->
        output
        |> String.split(<<0>>, trim: true)
        |> Enum.flat_map(&driver_name/1)
        |> Enum.uniq()
        |> Enum.reduce_while({:ok, []}, fn name, {:ok, acc} ->
          if String.contains?(name, ["=", "\n", <<0>>]) do
            {:halt,
             {:error,
              "git_inspect cannot disable the filter driver '#{name}' (unsupported name). Remove it from the Git config."}}
          else
            flags =
              Enum.flat_map(~w(clean process), &["-c", "filter.#{name}.#{&1}="]) ++
                ["-c", "filter.#{name}.required=false"]

            {:cont, {:ok, acc ++ flags}}
          end
        end)

      _ ->
        {:error, "git_inspect could not read the Git filter configuration."}
    end
  end

  defp filter_overrides(_, _, _), do: {:ok, []}

  # Entries look like `filter.<name>.<variable>\n<value>`. The name may contain dots.
  defp driver_name(entry) do
    [key | _] = String.split(entry, "\n", parts: 2)

    with "filter." <> rest <- key,
         [variable | reversed_name] when variable in ["clean", "process"] <-
           rest |> String.split(".") |> Enum.reverse(),
         name when name != "" <- reversed_name |> Enum.reverse() |> Enum.join(".") do
      [name]
    else
      _ -> []
    end
  end

  defp git(env, cd, args) do
    case env.exec_command("git", @common ++ args, cd: cd) do
      {:ok, %{exit_code: code, output: output}} -> {:ok, code, output}
      other -> {:error, other}
    end
  end

  defp valid_args?(_, []), do: true
  defp valid_args?(_, ["--" | paths]), do: Enum.all?(paths, &safe_path?/1)

  defp valid_args?("log", [flag, n | rest]) when flag in ["-n", "--max-count", "--skip"] do
    Regex.match?(~r/\A\d+\z/, n) and valid_args?("log", rest)
  end

  defp valid_args?(operation, [arg | rest]) do
    allowed =
      case operation do
        "status" ->
          arg in @status or
            Regex.match?(
              ~r/\A(?:--porcelain=(?:v?[12])|--untracked-files=(?:no|normal|all)|--ignored=(?:traditional|matching|no)|-u(?:no|normal|all))\z/,
              arg
            )

        "diff" ->
          arg in @diff or Regex.match?(~r/\A(?:-U\d+|--unified=\d+)\z/, arg) or revision?(arg)

        "log" ->
          arg in @log or log_option?(arg) or revision?(arg)
      end

    allowed and valid_args?(operation, rest)
  end

  # `%G` placeholders (signature status, signer, key) verify signatures through an external program.
  defp log_option?(arg) do
    cond do
      Regex.match?(
        ~r/\A(?:-\d+|--(?:max-count|skip)=\d+|--(?:since|until|author|grep)=.+)\z/,
        arg
      ) ->
        true

      Regex.match?(~r/\A--(?:format|pretty)=.+\z/, arg) ->
        not String.contains?(arg, "%G")

      true ->
        false
    end
  end

  # Refuses path-like text that git would read as a file: `..` segments, a leading `/` and
  # `rev:path` with a parent or absolute path. `a..b` and `a...b` are ranges of two revisions.
  @revision ~r/\A[a-zA-Z0-9_][a-zA-Z0-9_.\/@^~-]*\z/

  defp revision?(arg) do
    case String.split(arg, ":", parts: 2) do
      [rev, path] ->
        plain_revision?(rev) and safe_path?(path)

      [range] ->
        case String.split(range, ["...", ".."]) do
          [one] ->
            plain_revision?(one)

          [a, b] ->
            Enum.all?([a, b], &(&1 == "" or plain_revision?(&1))) and range != ".." and
              range != "..."

          _ ->
            false
        end
    end
  end

  defp plain_revision?(rev), do: Regex.match?(@revision, rev) and not String.contains?(rev, "..")

  defp safe_path?(path),
    do:
      path != "" and Path.type(path) == :relative and not String.starts_with?(path, ":") and
        ".." not in Path.split(path)

  defp quote_word(word),
    do:
      if(Regex.match?(~r/\A[a-zA-Z0-9_.,\/:@%+=^-]+\z/, word),
        do: word,
        else: "'" <> String.replace(word, "'", "'\\''") <> "'"
      )

  defp error(message), do: %{"is_error" => true, "output" => message, "details" => %{}}
end
