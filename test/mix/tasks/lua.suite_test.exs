defmodule Mix.Tasks.Lua.SuiteTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias Mix.Tasks.Lua.Suite

  @moduletag :tmp_dir

  defp write_lua(dir, name, body) do
    path = Path.join(dir, name)
    File.write!(path, body)
    path
  end

  describe "run/1" do
    test "prints a summary with passing and failing counts", %{tmp_dir: tmp_dir} do
      write_lua(tmp_dir, "good.lua", "return 1")
      write_lua(tmp_dir, "bad.lua", ~s|assert(1 == 2, "nope")\n|)

      output = capture_io(fn -> Suite.run(["--dir", tmp_dir]) end)

      assert output =~ ~r/passing:\s*1/
      assert output =~ ~r/failing:\s*1/
      assert output =~ "passing files: good"
      assert output =~ "bad.lua"
    end

    test "--filter restricts which files run", %{tmp_dir: tmp_dir} do
      write_lua(tmp_dir, "math_ops.lua", "return 1")
      write_lua(tmp_dir, "string_ops.lua", "return 1")

      output =
        capture_io(fn -> Suite.run(["--dir", tmp_dir, "--filter", "math"]) end)

      assert output =~ "math_ops"
      refute output =~ "string_ops"
    end

    test "--timeout flags slow files as timeout", %{tmp_dir: tmp_dir} do
      # An infinite loop. Without a per-file timeout this would hang
      # the test forever.
      write_lua(tmp_dir, "loop.lua", "while true do end\n")
      write_lua(tmp_dir, "ok.lua", "return 1")

      output =
        capture_io(fn ->
          Suite.run(["--dir", tmp_dir, "--timeout", "2000"])
        end)

      assert output =~ ~r/timeout:\s*1/
      assert output =~ "loop.lua"
      assert output =~ "passing files: ok"
      # Loop must NOT appear in the failing section — brutal_kill returning
      # {:exit, :killed} or nil must be categorised as timeout, not fail.
      refute output =~ "failing files"
    end

    test "exits 1 when --filter matches no files", %{tmp_dir: tmp_dir} do
      write_lua(tmp_dir, "a.lua", "return 1")

      assert_raise Mix.Error, ~r/--filter/, fn ->
        Suite.run(["--dir", tmp_dir, "--filter", "zzz"])
      end
    end

    test "exits 1 when no files pass", %{tmp_dir: tmp_dir} do
      write_lua(tmp_dir, "a.lua", "error('fail')")

      assert catch_exit(capture_io(fn -> Suite.run(["--dir", tmp_dir]) end)) == {:shutdown, 1}
    end

    test "raises when the dir does not exist", %{tmp_dir: tmp_dir} do
      assert_raise Mix.Error, ~r/does not exist/, fn ->
        Suite.run(["--dir", Path.join(tmp_dir, "nonexistent")])
      end
    end
  end

  describe "--status" do
    test "summarises a fixture skip file with totals and categories", %{tmp_dir: tmp_dir} do
      skip_file = Path.join(tmp_dir, "skips.exs")

      File.write!(skip_file, """
      %{
        "a.lua" => [%{lines: :all, category: :unimplemented, reason: "t", issue: nil}],
        "b.lua" => [
          %{lines: 1..3, category: :stdlib, reason: "t", issue: 42},
          %{lines: 10..10, category: :executor, reason: "t", issue: nil}
        ]
      }
      """)

      output = capture_io(fn -> Suite.run(["--status", "--skip-file", skip_file]) end)

      assert output =~ "a.lua"
      assert output =~ ":all pending triage"
      assert output =~ "b.lua"
      assert output =~ "stdlib×1"
      assert output =~ "executor×1"
      assert output =~ "Total: 4 skipped lines across 2 ranges in 1 files. 1 files pending initial triage."
      assert output =~ "By category: stdlib 1, executor 1"
      assert output =~ "By issue: 1 ranges linked, 1 unassigned."
    end
  end

  describe "--audit" do
    test "reports CANDIDATE when a :all entry's file passes outright", %{tmp_dir: tmp_dir} do
      write_lua(tmp_dir, "passing.lua", "return 1\n")
      skip_file = Path.join(tmp_dir, "skips.exs")

      File.write!(skip_file, """
      %{"passing.lua" => [%{lines: :all, category: :unimplemented, reason: "t", issue: nil}]}
      """)

      output =
        capture_io(fn ->
          Suite.run(["--audit", "--dir", tmp_dir, "--skip-file", skip_file, "--timeout", "5000"])
        end)

      assert output =~ "passing.lua"
      assert output =~ "CANDIDATE"
      assert output =~ "1 promotion candidates"
    end

    test "reports STALE when a specific range is no longer needed", %{tmp_dir: tmp_dir} do
      write_lua(tmp_dir, "a.lua", "local x = 1\nreturn x\n")
      skip_file = Path.join(tmp_dir, "skips.exs")

      File.write!(skip_file, """
      %{"a.lua" => [%{lines: 1..1, category: :executor, reason: "t", issue: nil}]}
      """)

      output =
        capture_io(fn ->
          Suite.run(["--audit", "--dir", tmp_dir, "--skip-file", skip_file, "--timeout", "5000"])
        end)

      assert output =~ "a.lua:1"
      assert output =~ "STALE"
      assert output =~ "1 stale entries"
    end

    test "reports ACTIVE when a :all entry's file still fails without ranges", %{tmp_dir: tmp_dir} do
      write_lua(tmp_dir, "broken.lua", "assert(false, 'still bad')\n")
      skip_file = Path.join(tmp_dir, "skips.exs")

      File.write!(skip_file, """
      %{"broken.lua" => [%{lines: :all, category: :unimplemented, reason: "t", issue: nil}]}
      """)

      output =
        capture_io(fn ->
          Suite.run(["--audit", "--dir", tmp_dir, "--skip-file", skip_file, "--timeout", "5000"])
        end)

      assert output =~ "broken.lua"
      assert output =~ "ACTIVE"
      assert output =~ "first failure at line 1"
    end

    test "labels failures that lack a :line field with the exception name", %{tmp_dir: tmp_dir} do
      # Syntax garbage triggers Lua.CompilerException, which carries
      # formatted error messages but no top-level :line field. Audit
      # should fall back to a struct-name label instead of bare "?".
      write_lua(tmp_dir, "bad_syntax.lua", "@@@ not lua @@@\n")
      skip_file = Path.join(tmp_dir, "skips.exs")

      File.write!(skip_file, """
      %{"bad_syntax.lua" => [%{lines: :all, category: :unimplemented, reason: "t", issue: nil}]}
      """)

      output =
        capture_io(fn ->
          Suite.run(["--audit", "--dir", tmp_dir, "--skip-file", skip_file, "--timeout", "5000"])
        end)

      assert output =~ "bad_syntax.lua"
      assert output =~ "ACTIVE"
      assert output =~ "unknown line (CompilerException)"
    end
  end

  describe "skip-file validation" do
    test "raises when a file mixes lines: :all with specific ranges", %{tmp_dir: tmp_dir} do
      skip_file = Path.join(tmp_dir, "skips.exs")

      File.write!(skip_file, """
      %{
        "mixed.lua" => [
          %{lines: :all, category: :unimplemented, reason: "t", issue: nil},
          %{lines: 1..3, category: :stdlib, reason: "t", issue: nil}
        ]
      }
      """)

      assert_raise ArgumentError, ~r/mixed\.lua mixes `lines: :all`/, fn ->
        Suite.run(["--status", "--skip-file", skip_file])
      end
    end
  end
end
