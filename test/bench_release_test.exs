defmodule Lua.BenchReleaseTest do
  use ExUnit.Case, async: true

  alias Lua.BenchRelease

  # What Benchee prints, cut to the lines that matter.
  defp output(chunk_ms, memory_kb \\ "559.28", luerl_ms \\ "228.75") do
    """

    === Table Sort (mode: quick) ===

    Operating System: macOS
    Benchmarking lua (chunk) ...

    ##### With input medium (n=100) #####
    Name                  ips        average  deviation         median         99th %
    lua (chunk)        3.79 K      263.58 μs    ±60.60%      #{chunk_ms} ms      764.19 μs
    luerl              3.21 K      311.23 μs    ±57.44%      #{luerl_ms} μs      869.60 μs

    Comparison:
    lua (chunk)        3.79 K
    luerl              3.21 K - 1.18x slower +47.65 μs

    Memory usage statistics:

    Name           Memory usage
    lua (chunk)       #{memory_kb} KB
    luerl             668.53 KB - 1.20x memory usage +109.25 KB

    **All measurements for memory usage were the same**
    """
  end

  @row {"Table Sort", "medium (n=100)", "lua (chunk)"}

  # A run function that hands out one output per side and mode, and records
  # which were asked for.
  defp runner(outputs) do
    fn side, mode ->
      send(self(), {:ran, side, mode})
      Map.fetch!(outputs, {side, mode})
    end
  end

  defp same(mode, old, new) do
    %{{:old_first, mode} => old, {:new, mode} => new, {:old_second, mode} => old}
  end

  describe "parse/1" do
    test "reads the median and memory of our rows and leaves the controls out" do
      assert BenchRelease.parse(output("2.00")) == %{@row => %{time: 2000.0, memory: 559.28 * 1024}}
    end

    test "reads the memory table Benchee prints when samples differ" do
      text = """
      === x (mode: full) ===
      Memory usage statistics:

      Name                  average  deviation         median         99th %
      lua (chunk)            2.50 MB     ±0.10%        2.50 MB        2.51 MB
      """

      assert BenchRelease.parse(text) == %{{"x", "", "lua (chunk)"} => %{memory: 2.5 * 1024 * 1024}}
    end
  end

  describe "compare/4" do
    test "judges a row against the slower of the two old runs" do
      old_fast = BenchRelease.parse(output("1.00"))
      old_slow = BenchRelease.parse(output("1.20"))

      assert BenchRelease.compare(old_fast, BenchRelease.parse(output("1.30")), old_slow, 10) == []

      assert [%{metric: :time, old: 1200.0, new: 1500.0}] =
               BenchRelease.compare(old_fast, BenchRelease.parse(output("1.50")), old_slow, 10)
    end

    test "judges memory by the same limit" do
      old = BenchRelease.parse(output("1.00", "100"))
      new = BenchRelease.parse(output("1.00", "120"))

      assert [%{metric: :memory}] = BenchRelease.compare(old, new, old, 10)
    end
  end

  describe "check/2" do
    test "runs a script once when no row is over" do
      run = runner(same("quick", {:ok, output("1.00")}, {:ok, output("1.05")}))

      assert {:ok, %{over: []}} = BenchRelease.check("fibonacci", run)
      refute_received {:ran, _, "full"}
    end

    test "reports a row that is over again in full mode" do
      outputs =
        Map.merge(
          same("quick", {:ok, output("1.00")}, {:ok, output("1.20")}),
          same("full", {:ok, output("1.00")}, {:ok, output("1.18")})
        )

      assert {:ok, %{over: [%{limit: 10} = row]} = result} = BenchRelease.check("fibonacci", runner(outputs))
      assert row.new == 1180.0

      report = BenchRelease.report([{"fibonacci", {:ok, result}}])
      assert report =~ "| fibonacci | Table Sort, medium (n=100), lua (chunk) | time | 1.0 ms | 1.18 ms | +18% | 10% |"
    end

    test "drops a row that is not over the second time" do
      outputs =
        Map.merge(
          same("quick", {:ok, output("1.00")}, {:ok, output("1.20")}),
          same("full", {:ok, output("1.00")}, {:ok, output("1.02")})
        )

      assert {:ok, %{over: []} = result} = BenchRelease.check("fibonacci", runner(outputs))
      assert BenchRelease.report([{"fibonacci", {:ok, result}}]) =~ "No row over its limit."
    end

    test "allows the jumpy scripts 15%" do
      run = runner(same("quick", {:ok, output("1.00")}, {:ok, output("1.14")}))

      assert {:ok, %{over: []}} = BenchRelease.check("oop", run)
    end

    test "takes the second look at table_ops in quick mode" do
      run = runner(same("quick", {:ok, output("1.00")}, {:ok, output("1.20")}))

      assert {:ok, %{over: [_]}} = BenchRelease.check("table_ops", run)
      refute_received {:ran, _, "full"}
    end

    test "skips a script the old tree cannot run, and fails one the new tree cannot" do
      old_broken = runner(%{{:old_first, "quick"} => {:error, "boom"}})
      assert BenchRelease.check("fibonacci", old_broken) == {:skipped, :old_first}

      new_broken = runner(%{{:old_first, "quick"} => {:ok, output("1.00")}, {:new, "quick"} => {:error, "boom"}})
      assert BenchRelease.check("fibonacci", new_broken) == {:failed, :new}
    end

    test "does not pass a run that printed no figures" do
      run = runner(%{{:old_first, "quick"} => {:ok, "nothing"}})

      assert BenchRelease.check("fibonacci", run) == {:failed, :old_first}
    end

    test "says when the two old runs disagree" do
      outputs = %{
        {:old_first, "quick"} => {:ok, output("1.00")},
        {:new, "quick"} => {:ok, output("1.00")},
        {:old_second, "quick"} => {:ok, output("2.00")}
      }

      assert {:ok, result} = BenchRelease.check("fibonacci", runner(outputs))
      assert BenchRelease.report([{"fibonacci", {:ok, result}}]) =~ "The machine was busy"
    end
  end
end
