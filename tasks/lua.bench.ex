defmodule Mix.Tasks.Lua.Bench do
  @shortdoc "Runs the benchmarks harness in benchmarks/ (contributors only)"
  @moduledoc """
  Runs one of the Benchee scripts in `benchmarks/`.

  > #### Contributor-only task {: .info}
  >
  > This task is intended for development of the `:lua` library itself.
  > It is not shipped to Hex: it shells out to `mix run` under
  > `MIX_ENV=benchmark`, which requires Benchee/Luerl/luaport deps that
  > only exist in this repo's `mix.exs`, and it reads from
  > `benchmarks/`, which is not part of the Hex package.

  Each script is a standalone `.exs` file that already compares this
  VM against Luerl (and C Lua via `:luaport` when available). The
  task is a convenience wrapper that

    * discovers the available workloads from `benchmarks/*.exs`,
    * re-runs each under `MIX_ENV=benchmark` (the Benchee, Luerl, and
      luaport deps are gated to that env in `mix.exs`),
    * forwards the child process's stdout/stderr.

  ## Usage

      mix lua.bench                          # run all workloads (quick mode)
      mix lua.bench --workload fibonacci     # run one
      mix lua.bench --list                   # print available workloads
      mix lua.bench --workload fibonacci --workload closures
                                             # run several
      LUA_BENCH_MODE=full mix lua.bench      # long runs + memory_time + n-sweep
      mix lua.bench --release v1.2.0         # is this tree slower than that release?

  ## Options

    * `--workload NAME` — Workload to run (basename of a file under
      `benchmarks/`, without the `.exs`). May be repeated; if omitted,
      every workload is run.
    * `--list` — Print the available workloads and exit.
    * `--release REF` — The release check, described below.
    * `--lock DIR` — With `--release`, create this directory before each
      compile and script run and remove it after, waiting while it already exists.
      For machines where several people or agents benchmark.

  ## The release check

  `mix lua.bench --release v1.2.0` checks out the old ref in a temporary
  git worktree, gives it this tree's `benchmarks/`, and runs a fixed list of
  scripts one at a time: old, new, old. "New" is the working tree as it is,
  uncommitted changes included. `--workload` replaces the list.

  It sets `LUA_BENCH_SET=short` (no "eval" rows, no 8-item encode/decode
  rows, a brief memory measurement) and prints only the rows over their
  limit: time or memory more than 10% worse than the worse of the two old
  runs, 15% for `oop`, `pattern_edges` and the string scripts. The Luerl rows
  are controls and are not judged. A script with a row over is run once more,
  in full mode (`table_ops` in quick mode), and the row is printed only if it
  is over again. It takes about 20 minutes when no row is over, and up to 15
  minutes more for each script run again. Each run's output is kept under
  `_build/lua_bench/`.

  A printed row is a reason to look, not proof of a slowdown. Benchee's memory
  figures, and sometimes its times, depend on when the garbage collector ran.
  Check a memory row with `mix profile.tprof --type memory`, and a time row
  with a plain timed loop, in both trees.

  ## Run modes

  The benchmark scripts read the `LUA_BENCH_MODE` environment variable
  (see `benchmarks/helpers.exs`):

    * **default (`quick`)** — short Benchee windows (1 s warmup, 3 s
      measurement, memory_time off) for fast development iteration.
      A workload takes 12 s to 2 minutes; all of them about 12 minutes.
    * **`full`** — long windows (2 s warmup, 10 s measurement, memory
      time on) plus a sweep of multiple input sizes for the table
      workloads. Use this for any numbers you publish (PR descriptions,
      ROADMAP.md). A workload takes up to 9 minutes; all of them about
      45 minutes.

  ## Notes

  This task shells out to `mix run` in the `:benchmark` env so the
  Benchee/Luerl/luaport deps are available. If `mix deps.get` hasn't
  been run in that env, the child process will print Mix's standard
  "could not find dependency" error.
  """

  use Mix.Task

  alias Lua.BenchRelease

  @bench_dir "benchmarks"

  @impl Mix.Task
  def run(args) do
    {opts, _positional} =
      OptionParser.parse!(args,
        strict: [workload: :keep, list: :boolean, release: :string, lock: :string]
      )

    workloads = available_workloads()

    if workloads == [] do
      Mix.raise("no benchmark scripts found in #{@bench_dir}/")
    end

    requested = Keyword.get_values(opts, :workload)

    cond do
      Keyword.get(opts, :list, false) ->
        Enum.each(workloads, fn name -> Mix.shell().info(name) end)

      ref = opts[:release] ->
        defaults = if requested == [], do: BenchRelease.workloads(), else: requested
        release_check(ref, pick_workloads(workloads, defaults), opts[:lock])

      true ->
        workloads |> pick_workloads(requested) |> Enum.each(&run_workload/1)
    end
  end

  defp available_workloads do
    case File.ls(@bench_dir) do
      {:ok, entries} ->
        entries
        |> Enum.filter(&String.ends_with?(&1, ".exs"))
        |> Enum.map(&Path.rootname(&1, ".exs"))
        |> List.delete("helpers")
        |> Enum.sort()

      {:error, _} ->
        []
    end
  end

  defp pick_workloads(available, []), do: available

  defp pick_workloads(available, requested) do
    unknown = requested -- available

    if unknown != [] do
      Mix.raise(
        "unknown workload(s): #{Enum.join(unknown, ", ")}. " <>
          "Available: #{Enum.join(available, ", ")}"
      )
    end

    Enum.filter(available, &(&1 in requested))
  end

  defp run_workload(name) do
    script = Path.join(@bench_dir, "#{name}.exs")
    Mix.shell().info("==> #{name}")

    {_output, status} =
      System.cmd("mix", ["run", script],
        env: [{"MIX_ENV", "benchmark"}],
        into: IO.stream(:stdio, :line),
        stderr_to_stdout: true
      )

    if status != 0 do
      Mix.raise("benchmark #{name} exited with status #{status}")
    end
  end

  defp release_check(ref, workloads, lock) do
    sha = git!(["rev-parse", "--verify", "--quiet", "#{ref}^{commit}"], "unknown git ref: #{ref}")
    short = String.slice(sha, 0, 9)
    stamp = System.os_time(:second)
    old_tree = Path.join(System.tmp_dir!(), "lua-bench-#{short}-#{stamp}")
    out_dir = Path.expand("_build/lua_bench/#{short}-#{stamp}")
    File.mkdir_p!(out_dir)

    git!(["worktree", "add", "--detach", old_tree, sha], "could not check out #{ref}")

    try do
      File.rm_rf!(Path.join(old_tree, @bench_dir))
      File.cp_r!(@bench_dir, Path.join(old_tree, @bench_dir))

      # Both trees are compiled before the first run, so no compile is timed.
      # A compile is load too, so it waits for the lock like a run does.
      with_lock(lock, fn ->
        prepare!(old_tree, ["deps.get"])
        Enum.each([old_tree, File.cwd!()], &prepare!(&1, ["compile"]))
      end)

      results =
        Enum.map(workloads, fn name ->
          Mix.shell().info("==> #{name}: old, new, old")
          {name, BenchRelease.check(name, &release_run(name, &1, &2, old_tree, out_dir, lock))}
        end)

      Mix.shell().info("\nAgainst #{ref} (#{short}). Output of each run: #{out_dir}\n")
      Mix.shell().info(BenchRelease.report(results))

      if Enum.any?(results, &match?({_, {:failed, _}}, &1)) do
        Mix.raise("the release check is incomplete: a script failed")
      end
    after
      System.cmd("git", ["worktree", "remove", "--force", old_tree])
    end
  end

  defp release_run(name, side, mode, old_tree, out_dir, lock) do
    tree = if side == :new, do: File.cwd!(), else: old_tree

    {output, status} =
      with_lock(lock, fn ->
        mix(tree, ["run", Path.join(@bench_dir, "#{name}.exs")], [
          {"LUA_BENCH_MODE", mode},
          {"LUA_BENCH_SET", "short"}
        ])
      end)

    File.write!(output_file(out_dir, "#{name}.#{mode}.#{side}"), output)

    if status == 0, do: {:ok, output}, else: {:error, output}
  end

  # A second look can use the same mode as the first: keep both.
  defp output_file(dir, name) do
    first = Path.join(dir, "#{name}.txt")
    if File.exists?(first), do: Path.join(dir, "#{name}.again.txt"), else: first
  end

  defp with_lock(nil, fun), do: fun.()

  defp with_lock(dir, fun) do
    case File.mkdir(dir) do
      :ok ->
        try do
          fun.()
        after
          File.rmdir(dir)
        end

      {:error, :eexist} ->
        Mix.shell().info("waiting for the lock #{dir}")
        Process.sleep(:timer.minutes(1))
        with_lock(dir, fun)

      {:error, reason} ->
        Mix.raise("cannot create the lock #{dir}: #{:file.format_error(reason)}")
    end
  end

  defp prepare!(tree, args) do
    case mix(tree, args, [{"MIX_OS_DEPS_COMPILE_PARTITION_COUNT", "1"}]) do
      {_output, 0} -> :ok
      {output, _status} -> Mix.raise("mix #{Enum.join(args, " ")} failed in #{tree}:\n#{output}")
    end
  end

  # Both trees must run on the Elixir and Erlang running this task. A version
  # manager would otherwise pick them from each tree's own config.
  defp mix(tree, args, env) do
    elixir_bin = Path.expand("../../bin", to_string(:code.lib_dir(:elixir)))
    erlang_bin = Path.join(to_string(:code.root_dir()), "bin")
    path = Enum.join([elixir_bin, erlang_bin, System.get_env("PATH")], ":")

    System.cmd(Path.join(elixir_bin, "mix"), args,
      cd: tree,
      env: [{"PATH", path}, {"MIX_ENV", "benchmark"} | env],
      stderr_to_stdout: true
    )
  end

  defp git!(args, message) do
    case System.cmd("git", args) do
      {output, 0} -> String.trim(output)
      {_output, _status} -> Mix.raise(message)
    end
  end
end
