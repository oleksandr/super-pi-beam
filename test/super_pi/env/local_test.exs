defmodule SuperPi.Env.LocalTest do
  use ExUnit.Case, async: false

  alias SuperPi.Env.Local

  setup do
    dir = Path.join(System.tmp_dir!(), "env_defects_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    %{dir: dir}
  end

  describe "Local.edit_file / write_file" do
    test "edit_file with empty old_text returns an error and leaves the file unchanged", %{
      dir: dir
    } do
      path = Path.join(dir, "f.txt")
      File.write!(path, "abc")

      result = Local.edit_file(path, "", "X")

      assert File.read!(path) == "abc", "file was corrupted: #{inspect(File.read!(path))}"
      assert {:error, _} = result
    end

    test "write_file replaces the file atomically (new inode via rename)", %{dir: dir} do
      path = Path.join(dir, "f.txt")
      File.write!(path, "old")
      %{inode: before_inode} = File.stat!(path)

      :ok = Local.write_file(path, "new content")

      %{inode: after_inode} = File.stat!(path)
      assert File.read!(path) == "new content"

      assert after_inode != before_inode,
             "file was truncated and rewritten in place; a crash mid-write loses data"
    end
  end

  describe "walk_dir follows symlinks" do
    test "a symlink cycle is not traversed by list_files", %{dir: dir} do
      File.mkdir_p!(Path.join(dir, "a"))
      File.write!(Path.join([dir, "a", "real.txt"]), "x")
      :ok = File.ln_s(dir, Path.join([dir, "a", "loop"]))

      {:ok, files} = Local.list_files(dir)

      assert "a/real.txt" in files
      looped = Enum.filter(files, &String.contains?(&1, "loop"))

      assert looped == [],
             "recursed through the symlink cycle, got #{length(looped)} aliased paths"
    end
  end

  describe "gitignore matcher" do
    test "negation pattern re-includes a file", %{dir: dir} do
      File.write!(Path.join(dir, ".gitignore"), "*.log\n!keep.log\n")
      File.write!(Path.join(dir, "keep.log"), "k")
      File.write!(Path.join(dir, "drop.log"), "d")

      {:ok, files} = Local.list_files(dir)
      assert "keep.log" in files
      refute "drop.log" in files
    end

    test "leading-slash pattern only matches at the root", %{dir: dir} do
      File.write!(Path.join(dir, ".gitignore"), "/data\n")
      File.mkdir_p!(Path.join(dir, "data"))
      File.write!(Path.join([dir, "data", "root.txt"]), "r")
      File.mkdir_p!(Path.join([dir, "sub", "data"]))
      File.write!(Path.join([dir, "sub", "data", "nested.txt"]), "n")

      {:ok, files} = Local.list_files(dir)
      refute "data/root.txt" in files
      assert "sub/data/nested.txt" in files
    end

    test "nested .gitignore files are honoured", %{dir: dir} do
      File.mkdir_p!(Path.join(dir, "sub"))
      File.write!(Path.join([dir, "sub", ".gitignore"]), "secret.txt\n")
      File.write!(Path.join([dir, "sub", "secret.txt"]), "s")
      File.write!(Path.join([dir, "sub", "ok.txt"]), "o")

      {:ok, files} = Local.list_files(dir)
      assert "sub/ok.txt" in files
      refute "sub/secret.txt" in files
    end

    test "** patterns match across directories", %{dir: dir} do
      File.write!(Path.join(dir, ".gitignore"), "docs/**/gen.txt\n")
      File.mkdir_p!(Path.join([dir, "docs", "a", "b"]))
      File.write!(Path.join([dir, "docs", "a", "b", "gen.txt"]), "g")
      File.write!(Path.join([dir, "docs", "a", "b", "keep.txt"]), "k")

      {:ok, files} = Local.list_files(dir)
      assert "docs/a/b/keep.txt" in files
      refute "docs/a/b/gen.txt" in files
    end
  end

  describe "relative paths vs bash cd" do
    test "write honours the same `cd` argument as bash for relative paths", %{dir: dir} do
      rel = "cd_inconsistency_#{System.unique_integer([:positive])}.txt"
      on_exit(fn -> File.rm(Path.expand(rel)) end)

      bash = SuperPi.Tools.execute("bash", %{"command" => "pwd", "cd" => dir})
      assert String.trim(bash["output"]) |> Path.basename() == Path.basename(dir)

      SuperPi.Tools.execute("write", %{"path" => rel, "content" => "x", "cd" => dir})

      assert File.exists?(Path.join(dir, rel)),
             "relative write ignored `cd` and landed in the VM cwd: #{File.exists?(Path.expand(rel))}"
    end
  end
end
