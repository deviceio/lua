# Run with: MIX_ENV=benchmark mix run benchmarks/gc_memory.exs
#
# Time and memory of a long-lived state, with collection off (`gc: :manual`) and
# with `gc: :auto`. Every render builds 1,000 row tables, joins them into a
# string and keeps nothing, so whatever the state holds afterwards is garbage.
#
# One Benchee iteration is one whole session: a new state, made in `before_each`
# and so not timed, then a fixed number of renders. An uncollected state grows
# from render to render, so the time of a single render depends on how many came
# before it, and Benchee chooses how many times to iterate. A session always
# does the same work.
#
#   * server loop: one `Lua.call_function!/3` per render, each on the state the
#     call before returned
#   * one evaluation: one `Lua.eval!/2` that renders in a loop
#
# `never grows` runs every render of the server loop on the same new state and
# throws the result away. It never needs a collection, so it is what `gc: :auto`
# is compared against for the price of collecting.
#
# Benchee's memory figure is what a session allocated in total, not what the
# state holds at the end. The script measures the latter itself, in a separate
# step after Benchee, as `:erts_debug.flat_size/1` of the VM state in bytes.
#
# Run modes (see benchmarks/helpers.exs):
#   default                — quick mode; too short for the slow sessions to
#                            give more than a sample or two
#   LUA_BENCH_MODE=full    — longer windows + memory_time, for publishable numbers
#
# Environment: RENDERS per session (default 200), ROWS per render (1000),
# OUTPUT_DIR (when set, the figures are also written there as CSV).

Code.require_file("helpers.exs", __DIR__)

defmodule GCMemory do
  @moduledoc false
  @script """
  function render(n)
    local rows = {}
    for i = 1, n do rows[i] = { tag = "li", attrs = { class = "row" }, children = { "item " .. i } } end
    local out = {}
    for i, r in ipairs(rows) do out[i] = "<" .. r.tag .. ">" .. r.children[1] .. "</" .. r.tag .. ">" end
    return table.concat(out)
  end
  """

  def renders, do: env("RENDERS", 200)
  def rows, do: env("ROWS", 1_000)

  defp env(name, default), do: name |> System.get_env(to_string(default)) |> String.to_integer()

  def new(mode) do
    {_, lua} = Lua.eval!(Lua.new(gc: mode), @script)
    lua
  end

  # A job whose state is made, and the last session's garbage collected, outside
  # the measurement.
  def job(mode, session) do
    {session,
     before_each: fn _ ->
       :erlang.garbage_collect()
       new(mode)
     end}
  end

  # Sessions. Each returns `:ok`: Benchee's memory measurement copies the return
  # value to another process, and an uncollected state is large.

  def server(lua, renders, rows) do
    Enum.reduce(1..renders, lua, fn _, lua -> render(lua, rows) end)
    :ok
  end

  def never_grows(lua, renders, rows), do: Enum.each(1..renders, fn _ -> render(lua, rows) end)

  def evaluation(lua, renders, rows) do
    Lua.eval!(lua, "for i = 1, #{renders} do render(#{rows}) end")
    :ok
  end

  defp render(lua, rows) do
    {[_page], lua} = Lua.call_function!(lua, [:render], [rows])
    lua
  end

  # Retained size, measured apart from Benchee.

  # The size of the state each call of a server loop returned.
  def server_sizes(mode, renders, rows) do
    isolated(fn ->
      {sizes, _lua} =
        Enum.map_reduce(1..renders, new(mode), fn _, lua ->
          lua = render(lua, rows)
          {bytes(lua), lua}
        end)

      sizes
    end)
  end

  # The size of the state after each render inside one evaluation, read by a
  # host function, and after the evaluation returned.
  def evaluation_sizes(mode, renders, rows) do
    isolated(fn ->
      lua =
        mode
        |> new()
        |> Lua.put_private(:sizes, [])
        |> Lua.set!([:sample], fn _, lua ->
          {[], Lua.put_private(lua, :sizes, [bytes(lua) | Lua.get_private!(lua, :sizes)])}
        end)

      {_, lua} = Lua.eval!(lua, "for i = 1, #{renders} do render(#{rows}) sample() end")
      {Enum.reverse(Lua.get_private!(lua, :sizes)), bytes(lua)}
    end)
  end

  defp bytes(%Lua{state: state}), do: :erts_debug.flat_size(state) * :erlang.system_info(:wordsize)

  # A new process, so no measurement inherits another's heap.
  defp isolated(fun), do: fun |> Task.async() |> Task.await(:infinity)

  def mb(bytes), do: :erlang.float_to_binary(bytes / 1_000_000, decimals: 2)

  # One CSV line per job, from a finished Benchee suite. Times are in ns.
  def results(suite, scenario) do
    Enum.map(suite.scenarios, fn %{job_name: job, run_time_data: time, memory_usage_data: memory} ->
      %{sample_size: samples, median: median, std_dev_ratio: deviation, ips: ips} = time.statistics

      "#{scenario},#{job},#{samples},#{median},#{deviation},#{ips},#{memory.statistics.median}\n"
    end)
  end
end

renders = GCMemory.renders()
rows = GCMemory.rows()

# A session takes seconds when nothing is collected, so full mode needs a longer
# window than the other scripts to get enough samples.
opts =
  case System.get_env("LUA_BENCH_MODE") do
    "full" -> Bench.opts(time: 60, warmup: 10)
    _ -> Bench.opts()
  end

Bench.banner("Server loop: a session of #{renders} renders of #{rows} rows")

server =
  Benchee.run(
    %{
      "gc: :manual" => GCMemory.job(:manual, &GCMemory.server(&1, renders, rows)),
      "gc: :auto" => GCMemory.job(:auto, &GCMemory.server(&1, renders, rows)),
      "never grows" => GCMemory.job(:manual, &GCMemory.never_grows(&1, renders, rows))
    },
    opts
  )

Bench.banner("One evaluation of #{renders} renders of #{rows} rows")

evaluation =
  Benchee.run(
    %{
      "gc: :manual" => GCMemory.job(:manual, &GCMemory.evaluation(&1, renders, rows)),
      "gc: :auto" => GCMemory.job(:auto, &GCMemory.evaluation(&1, renders, rows))
    },
    opts
  )

Bench.banner("Retained state size (not a Benchee figure)")

IO.puts("""
:erts_debug.flat_size/1 of the VM state, in bytes, on one session per mode.
Server loop: of the state each Lua.call_function!/3 returned. One evaluation:
of the state a host function is given after each render, and of the returned one.
""")

modes = [:manual, :auto]
server_sizes = for mode <- modes, do: {mode, GCMemory.server_sizes(mode, renders, rows)}
evaluation_sizes = for mode <- modes, do: {mode, GCMemory.evaluation_sizes(mode, renders, rows)}

for mode <- modes do
  sizes = server_sizes[mode]
  {during, returned} = evaluation_sizes[mode]

  IO.puts("""
  gc: #{inspect(mode)}
    server loop:    #{GCMemory.mb(List.last(sizes))} MB after #{renders} calls, #{GCMemory.mb(Enum.max(sizes))} MB at most
    one evaluation: #{GCMemory.mb(returned)} MB when it returned, #{GCMemory.mb(Enum.max(during))} MB at most between renders
  """)
end

if out_dir = System.get_env("OUTPUT_DIR") do
  File.mkdir_p!(out_dir)

  File.write!(Path.join(out_dir, "gc_memory_benchee.csv"), [
    "scenario,job,samples,median_ns,std_dev_ratio,ips,allocated_bytes\n",
    GCMemory.results(server, "server"),
    GCMemory.results(evaluation, "evaluation")
  ])

  File.write!(Path.join(out_dir, "gc_memory.csv"), [
    "scenario,mode,render,state_bytes\n",
    for {mode, sizes} <- server_sizes, {size, i} <- Enum.with_index(sizes, 1) do
      "server,#{mode},#{i},#{size}\n"
    end,
    for {mode, {sizes, _}} <- evaluation_sizes, {size, i} <- Enum.with_index(sizes, 1) do
      "evaluation,#{mode},#{i},#{size}\n"
    end
  ])

  IO.puts("Wrote CSV files to #{out_dir}")
end
