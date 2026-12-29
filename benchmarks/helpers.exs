# Shared configuration for the benchmark scripts under `benchmarks/`.
#
# Each script `Code.require_file/2`s this file at the top so the harness
# stays consistent across workloads. There is one knob — the
# `LUA_BENCH_MODE` env var — which selects between two pre-canned
# Benchee profiles:
#
#   * `quick` (default) — short windows for iteration during development.
#     Each Benchee.run takes ~4 seconds. Memory measurement is off.
#     A script takes 12 seconds to 2 minutes; see `mix help lua.bench`.
#
#   * `full` — longer windows + memory measurement, suitable for
#     end-of-cycle definitive numbers and for the figures we paste into
#     PR descriptions or ROADMAP.md.
#
# A second, independent knob is `LUA_BENCH_SET=short`, which trims what a
# run measures so that a release comparison is quick: the "eval" rows are
# skipped (the "chunk" rows time the same program without reading it), the
# encode/decode script leaves out its 8-item inputs, and quick mode adds a
# brief memory measurement. `mix lua.bench --release REF` sets it.
#
# Usage:
#
#     mix run benchmarks/fibonacci.exs                       # quick
#     LUA_BENCH_MODE=full mix run benchmarks/fibonacci.exs   # full
#     mix lua.bench                                          # quick across all
#     LUA_BENCH_MODE=full mix lua.bench                      # full across all
#
# Quick mode is intended for "did my change move the needle?" loops.
# Full mode is the source of truth for any number we publish.

defmodule Bench do
  @moduledoc false

  @doc """
  Returns the Benchee options keyword list for the current run mode.

  Mode is selected via the `LUA_BENCH_MODE` environment variable. Any
  value other than `"full"` is treated as quick mode.
  """
  def opts(extra \\ []) do
    base =
      case System.get_env("LUA_BENCH_MODE") do
        "full" -> [time: 10, warmup: 2, memory_time: 1]
        _ -> [time: 3, warmup: 1, memory_time: if(short?(), do: 0.2, else: 0)]
      end

    Keyword.merge(base, extra)
  end

  @doc """
  Whether the short set was asked for with `LUA_BENCH_SET=short`.
  """
  def short?, do: System.get_env("LUA_BENCH_SET") == "short"

  @doc """
  `Benchee.run/2`, without the "lua (eval)" job in the short set.
  """
  def run(jobs, opts) do
    jobs = if short?(), do: Map.delete(jobs, "lua (eval)"), else: jobs
    Benchee.run(jobs, opts)
  end

  @doc """
  Returns the input sizes for the encode/decode shapes.
  """
  def encode_sizes do
    if short?(), do: [512], else: [8, 512]
  end

  @doc """
  Returns the n-size sweep used by the multi-input table benchmarks.

  Quick mode runs a single representative size to keep iteration cheap.
  Full mode runs a sweep so we can see how a workload's perf curve
  changes with input size.
  """
  def table_inputs do
    case System.get_env("LUA_BENCH_MODE") do
      "full" -> [{"small (n=10)", 10}, {"medium (n=100)", 100}, {"large (n=1000)", 1000}]
      _ -> [{"medium (n=100)", 100}]
    end
  end

  @doc """
  Convenience helper. Prints the current mode at the top of a script so
  the run output is self-describing.
  """
  def banner(name) do
    mode = if System.get_env("LUA_BENCH_MODE") == "full", do: "full", else: "quick"
    IO.puts("\n=== #{name} (mode: #{mode}) ===\n")
  end
end
