# Run with: MIX_ENV=benchmark mix run benchmarks/gc_memory.exs [OUTPUT_DIR]
#
# Memory and time of a long-lived state, with collection off and with
# `gc: :auto`. Every render builds 1,000 row tables, joins them into a string and
# keeps nothing, so whatever the state holds afterwards is garbage.
#
#   * server loop: one state, one `Lua.call_function!/3` per render
#   * long evaluation: one `Lua.eval!/2` that renders in a loop
#
# `fresh` runs every render on the same new state and throws the result away. It
# never grows and never collects, so it is what `auto` costs extra.
#
# State size is `:erts_debug.flat_size/1` of the VM state, in bytes. The CSV also
# has `:erlang.external_size/1` of the same term, the process memory and the
# number of heap objects. Sizes are read between renders and are not timed.
#
# This script uses its own `:timer.tc` loop rather than Benchee: the figure that
# matters is how each call changes as the calls before it pile up.
#
# Environment: EVALS (default 200), LONG_EVALS (2000, `auto` only), ROWS (1000),
# RUNS (3).

defmodule GCMemory do
  @script """
  function render(n)
    local rows = {}
    for i = 1, n do rows[i] = { tag = "li", attrs = { class = "row" }, children = { "item " .. i } } end
    local out = {}
    for i, r in ipairs(rows) do out[i] = "<" .. r.tag .. ">" .. r.children[1] .. "</" .. r.tag .. ">" end
    return table.concat(out)
  end
  """

  def evals, do: env("EVALS", 200)
  def long_evals, do: env("LONG_EVALS", 2_000)
  def rows, do: env("ROWS", 1_000)
  def runs, do: env("RUNS", 3)

  defp env(name, default), do: name |> System.get_env(to_string(default)) |> String.to_integer()

  def new(mode) do
    options = if mode == :auto, do: [gc: :auto], else: []
    {_, lua} = Lua.eval!(Lua.new(options), @script)
    lua
  end

  # A new process for each run, so no run inherits another's heap.
  def isolated(fun), do: fun |> Task.async() |> Task.await(:infinity)

  def sizes(%Lua{state: state}) do
    %{
      state_bytes: :erts_debug.flat_size(state) * :erlang.system_info(:wordsize),
      external_bytes: :erlang.external_size(state),
      process_bytes: self() |> Process.info(:memory) |> elem(1),
      objects: map_size(state.tables) + map_size(state.upvalue_cells) + map_size(state.userdata)
    }
  end

  def server(mode, count) do
    isolated(fn ->
      initial = new(mode)
      rows = rows()

      {samples, _lua} =
        Enum.map_reduce(1..count, initial, fn i, lua ->
          from = if mode == :fresh, do: initial, else: lua
          {us, {[_page], after_call}} = :timer.tc(fn -> Lua.call_function!(from, [:render], [rows]) end)
          {Map.merge(sizes(after_call), %{eval: i, us: us}), after_call}
        end)

      samples
    end)
  end

  # One evaluation, timed with nothing in the way.
  def long_time(mode, count) do
    isolated(fn ->
      lua = new(mode)
      code = "for i = 1, #{count} do render(#{rows()}) end"
      {us, _} = :timer.tc(fn -> Lua.eval!(lua, code) end)
      us
    end)
  end

  # The same evaluation again, reading the sizes after every render.
  def long_sizes(mode, count) do
    isolated(fn ->
      lua =
        Lua.set!(new(mode), [:sample], fn [i], lua ->
          Process.put(:samples, [Map.put(sizes(lua), :eval, i) | Process.get(:samples, [])])
          {[], lua}
        end)

      Lua.eval!(lua, "for i = 1, #{count} do render(#{rows()}) sample(i) end")
      Enum.reverse(Process.get(:samples))
    end)
  end

  # The collections a server loop makes, counted apart from the timed runs.
  def collections(count) do
    isolated(fn ->
      stats = :counters.new(3, [])
      handler = {__MODULE__, make_ref()}
      :ok = :telemetry.attach(handler, [:lua, :gc, :stop], &__MODULE__.count/4, stats)

      rows = rows()

      Enum.reduce(1..count, new(:auto), fn _, lua ->
        {_, lua} = Lua.call_function!(lua, [:render], [rows])
        lua
      end)

      :telemetry.detach(handler)

      %{
        minor: :counters.get(stats, 1),
        major: :counters.get(stats, 2),
        us: System.convert_time_unit(:counters.get(stats, 3), :native, :microsecond)
      }
    end)
  end

  def count(_event, %{duration: duration}, %{mode: mode}, stats) do
    :counters.add(stats, if(mode == :minor, do: 1, else: 2), 1)
    :counters.add(stats, 3, duration)
  end

  def percentile(values, p) do
    sorted = Enum.sort(values)
    Enum.at(sorted, round(p * (length(sorted) - 1)))
  end

  def ms(us), do: :erlang.float_to_binary(us / 1000, decimals: 2)
  def mb(bytes), do: :erlang.float_to_binary(bytes / 1_000_000, decimals: 2)
end

out_dir =
  case System.argv() do
    [dir | _] -> dir
    [] -> Path.join(System.tmp_dir!(), "lua_gc_memory")
  end

File.mkdir_p!(out_dir)

evals = GCMemory.evals()
runs = GCMemory.runs()

IO.puts("Elixir #{System.version()}, OTP #{System.otp_release()}, lua #{Application.spec(:lua, :vsn)}")
IO.puts("#{evals} renders of #{GCMemory.rows()} rows, #{runs} runs\n")

# Warm up the code paths before anything is timed.
for mode <- [:off, :auto, :fresh], do: GCMemory.server(mode, 5)

# The order turns from run to run, so no mode always goes first.
server =
  for run <- 1..runs, reduce: %{} do
    acc ->
      {later, first} = Enum.split([:off, :auto, :fresh], rem(run - 1, 3))

      Enum.reduce(first ++ later, acc, fn mode, acc ->
        samples = GCMemory.server(mode, evals)
        Map.update(acc, mode, [samples], &(&1 ++ [samples]))
      end)
  end

long_auto = GCMemory.server(:auto, GCMemory.long_evals())

header = "scenario,mode,run,eval,time_us,state_bytes,external_bytes,process_bytes,objects\n"

row = fn scenario, mode, run, s ->
  "#{scenario},#{mode},#{run},#{s.eval},#{s[:us]},#{s.state_bytes},#{s.external_bytes},#{s.process_bytes},#{s.objects}\n"
end

long_times =
  for run <- 1..runs, mode <- if(rem(run, 2) == 1, do: [:off, :auto], else: [:auto, :off]) do
    {mode, GCMemory.long_time(mode, evals)}
  end

long_sizes = for mode <- [:off, :auto], into: %{}, do: {mode, GCMemory.long_sizes(mode, evals)}

csv = [
  header,
  for({mode, all} <- server, {samples, run} <- Enum.with_index(all, 1), s <- samples, do: row.("server", mode, run, s)),
  for(s <- long_auto, do: row.("server_longer", :auto, 1, s)),
  for({mode, samples} <- long_sizes, s <- samples, do: row.("long_eval", mode, 1, s))
]

File.write!(Path.join(out_dir, "gc_memory.csv"), csv)

IO.puts("Server loop, time in ms, median over runs (lowest to highest run)\n")

for mode <- [:off, :auto, :fresh] do
  all = server[mode]

  stat = fn name, fun ->
    values = Enum.map(all, fn samples -> fun.(Enum.map(samples, & &1.us)) end)

    "#{name} #{GCMemory.ms(GCMemory.percentile(values, 0.5))} " <>
      "(#{GCMemory.ms(Enum.min(values))}-#{GCMemory.ms(Enum.max(values))})"
  end

  last = List.last(hd(all))

  IO.puts(
    Enum.join(
      [
        String.pad_trailing(to_string(mode), 6),
        stat.("median", &GCMemory.percentile(&1, 0.5)),
        stat.("p99", &GCMemory.percentile(&1, 0.99)),
        stat.("first 10", &GCMemory.percentile(Enum.take(&1, 10), 0.5)),
        stat.("last 10", &GCMemory.percentile(Enum.take(&1, -10), 0.5)),
        stat.("total", &Enum.sum/1)
      ],
      "  "
    )
  )

  IO.puts(
    "       after #{evals}: state #{GCMemory.mb(last.state_bytes)} MB, external #{GCMemory.mb(last.external_bytes)} MB, " <>
      "process #{GCMemory.mb(last.process_bytes)} MB, #{last.objects} objects"
  )
end

last = List.last(long_auto)
largest = long_auto |> Enum.map(& &1.state_bytes) |> Enum.max()

IO.puts(
  "\nauto over #{length(long_auto)} renders: state #{GCMemory.mb(last.state_bytes)} MB at the end, " <>
    "#{GCMemory.mb(largest)} MB at most, median #{GCMemory.ms(GCMemory.percentile(Enum.map(long_auto, & &1.us), 0.5))} ms"
)

collections = GCMemory.collections(evals)

IO.puts(
  "collections in #{evals} renders: #{collections.minor} minor, #{collections.major} major, " <>
    "#{GCMemory.ms(collections.us)} ms in all"
)

IO.puts("\nOne evaluation of #{evals} renders\n")

for mode <- [:off, :auto] do
  times = for {^mode, us} <- long_times, do: us
  samples = long_sizes[mode]
  peak = samples |> Enum.map(& &1.state_bytes) |> Enum.max()

  IO.puts(
    "#{String.pad_trailing(to_string(mode), 6)} total #{GCMemory.ms(GCMemory.percentile(times, 0.5))} ms " <>
      "(#{GCMemory.ms(Enum.min(times))}-#{GCMemory.ms(Enum.max(times))}), " <>
      "state #{GCMemory.mb(peak)} MB at most, #{GCMemory.mb(List.last(samples).state_bytes)} MB at the end"
  )
end

IO.puts("\nWrote #{Path.join(out_dir, "gc_memory.csv")}")
