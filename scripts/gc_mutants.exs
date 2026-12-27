# Puts one bug at a time into the collector and reports which checks notice it.
# It works on a copy of the project, so the checkout is never edited. Slow, and
# not part of CI: run it after changing the collector or its tests.
#
#     elixir scripts/gc_mutants.exs [results.tsv]
#
# ONLY=text runs the bugs whose name contains the text. SHARD=0/3 runs every third
# one, to split a run across shells. A bug whose text is no longer in the source
# is reported as STALE: update its entry below.
defmodule GCMutants do
  @moduledoc false
  @gc "lib/lua/vm/gc.ex"
  @state "lib/lua/vm/state.ex"
  @executor "lib/lua/vm/executor.ex"
  @dispatcher "lib/lua/vm/dispatcher.ex"
  @lua "lib/lua.ex"
  @vm "lib/lua/vm.ex"
  @stdlib "lib/lua/vm/stdlib.ex"
  @table "lib/lua/vm/stdlib/table.ex"

  @checks [
    unit: ~w(test/lua/vm/gc_test.exs),
    heap_writes: ~w(test/lua/vm/gc_write_sites_test.exs),
    property: ~w(test/lua/vm/gc_property_test.exs),
    weak: ~w(test/lua/vm/gc_weak_test.exs test/lua/vm/gc_weak_property_test.exs),
    automatic: ~w(test/lua/vm/gc_auto_test.exs test/lua/vm/gc_telemetry_test.exs),
    suite: ~w(--only gc_suite test/lua/vm/gc_suite_stress_test.exs)
  ]

  # {name, file, text, replacement, which occurrence of the text, from 0}
  @mutants [
    {"root: _G dropped", @gc, "      state.g_ref,\n", "", 0},
    {"root: metatables dropped", @gc, "      Map.values(state.metatables),\n", "", 0},
    {"root: private dropped", @gc, "      :maps.fold(fn key, value, acc -> [key, value | acc] end, [], private),\n", "", 0},
    {"root: private keys dropped", @gc, "      :maps.fold(fn key, value, acc -> [key, value | acc] end, [], private),\n", "      Map.values(private),\n", 0},
    {"root: open_upvalues dropped", @gc,
     "      for({_register, id} <- state.open_upvalues, do: {:upvalue_cell, id}),\n      keep", "      keep", 0},
    {"root: :keep dropped", @gc, "{:upvalue_cell, id}),\n      keep\n", "{:upvalue_cell, id}), (_ = keep; [])\n",
     0},
    {"trace: metatable edge dropped (hash-only table)", @gc, "do: [table.metatable, table.data | rest]",
     "do: [table.data | rest]", 0},
    {"trace: metatable edge dropped (array table)", @gc, "[table.metatable, table.data | :array", "[table.data | :array",
     0},
    {"trace: table keys dropped", @gc, "fn k, v, acc -> [k, v | acc] end", "fn _k, v, acc -> [v | acc] end", 0},
    {"trace: array part dropped", @gc, "fn _i, v, acc -> [v | acc] end", "fn _i, _v, acc -> acc end", 0},
    {"trace: userdata payload dropped", @gc, "drain([payload | rest], ctx", "drain(rest, ctx", 0},
    {"trace: Elixir function environment dropped", @gc, "drain([env | rest], ctx, {tables, cells, userdata,",
     "drain((_ = env; rest), ctx, {tables, cells, userdata,", 0},
    {"trace: functions under one key taken as one", @gc, "Enum.any?(seen, &same_terms?(&1, env))", "seen != []", 0},
    {"trace: functions with one capture in common taken as one", @gc,
     ":erts_debug.same(a, b) and same_terms?(as, bs)", ":erts_debug.same(a, b)", 0},
    {"trace: closure upvalues dropped", @gc, "drain_cells(Tuple.to_list(upvalues), rest, ctx, marks, n)",
     "(_ = upvalues; drain(rest, ctx, marks, n))", 1},
    {"trace: cell value dropped", @gc, "drain_cells(ids, [value | rest], ctx,", "drain_cells(ids, rest, ctx,", 0},
    {"trace: structs not entered", @gc, "  defp drain([map | rest], ctx, marks, n) when is_map(map) do\n",
     "  defp drain([%{__struct__: _} | rest], ctx, marks, n), do: drain(rest, ctx, marks, n)\n\n" <>
       "  defp drain([map | rest], ctx, marks, n) when is_map(map) do\n", 0},
    {"minor: remembered set ignored", @gc, "drain([minor_roots(state, keep), remembered, old_cell_values]",
     "drain([minor_roots(state, keep), (_ = remembered; []), old_cell_values]", 0},
    {"minor: old cells not scanned", @gc, "drain([minor_roots(state, keep), remembered, old_cell_values]",
     "drain([minor_roots(state, keep), remembered, (_ = old_cell_values; [])]", 0},
    {"minor: frees one old table (off by one)", @gc, "for id <- from..(next_id - 1)//1, not is_map_key(marked",
     "for id <- (from - 1)..(next_id - 1)//1, not is_map_key(marked", 0},
    {"major: young boundary one too high", @gc, "          | young_from: state.next_id,\n",
     "          | young_from: state.next_id + 1,\n", 0},
    {"minor: frees old cells", @gc, "id >= ctx.cells_from, not is_map_key(cells, id)", "not is_map_key(cells, id)", 0},
    {"minor: frees old userdata", @gc, "id >= gc.young_from, not is_map_key(userdata, id)",
     "not is_map_key(userdata, id)", 0},
    {"barrier: never remembers", @state, "remembered: :maps.put(id, true, state.gc.remembered)",
     "remembered: state.gc.remembered", 0},
    {"barrier bypassed: dispatcher field write 1", @dispatcher,
     "store_table(state, id, Table.put(table, name, value))",
     "%{state | tables: :maps.put(id, Table.put(table, name, value), state.tables)}", 0},
    {"barrier bypassed: dispatcher field write 2", @dispatcher,
     "store_table(state, id, Table.put(table, name, value))",
     "%{state | tables: :maps.put(id, Table.put(table, name, value), state.tables)}", 1},
    {"barrier bypassed: table_newindex, no metatable", @executor, "store_table(state, id, updated)",
     "%{state | tables: Map.put(state.tables, id, updated)}", 0},
    {"barrier bypassed: table_newindex, existing key", @executor, "store_table(state, id, updated)",
     "%{state | tables: Map.put(state.tables, id, updated)}", 1},
    {"barrier bypassed: table_newindex, no __newindex", @executor, "store_table(state, id, updated)",
     "%{state | tables: Map.put(state.tables, id, updated)}", 2},
    {"barrier: inlined executor write never records", @executor, "when id >= young_from,", "when id >= 0,", 0},
    {"barrier: inlined dispatcher write never records", @dispatcher, "when id >= young_from,", "when id >= 0,", 0},
    {"barrier bypassed: update_table", @state, "    put_table(state, id, fun.(fetch_table!(state, id)))",
     "    %{state | tables: Map.update!(state.tables, id, fun)}", 0},
    {"barrier bypassed: table.sort", @table, "{[], State.put_table(state, id, updated)}",
     "{[], %{state | tables: Map.put(state.tables, id, updated)}}", 0},
    {"barrier bypassed: next() order flush", @stdlib, "{flushed, State.put_table(state, id, flushed)}",
     "{flushed, %{state | tables: Map.put(state.tables, id, flushed)}}", 0},
    {"unwind: remembered set from entry", @state, "        gc: raised.gc,\n",
     "        gc: %{raised.gc | remembered: entry.gc.remembered},\n", 0},
    {"unwind: young boundary from entry", @state, "        gc: raised.gc,\n",
     "        gc: %{raised.gc | young_from: entry.gc.young_from},\n", 0},
    {"unwind: gc map from entry", @state, "        gc: raised.gc,\n", "", 0},
    {"safe point: guard removed", @gc, "def collect(%State{running: true}, _keep", "def collect(%State{running: :never}, _keep", 0},
    {"safe point: eval does not count as entry", @vm, "%{state | running: true})", "%{state | running: was_running})", 0},
    {"weak: __mode ignored", @gc, "defp weakness(%{weak?: true, tables: tables}, {:tref, id}) do",
     "defp weakness(%{weak?: :never, tables: tables}, {:tref, id}) do", 0},
    {"weak: keys and values swapped", @gc, "{true, false} -> :keys\n          {false, true} -> :values",
     "{true, false} -> :values\n          {false, true} -> :keys", 0},
    {"weak: userdata never removed", @gc, "defp collectable?({:udref, _}, _), do: true",
     "defp collectable?({:udref, _}, _), do: false", 0},
    {"weak: functions never removed", @gc, "do: judged_from == 0 or Enum.any?",
     "do: judged_from == :never or Enum.any?", 0},
    {"weak: in-run judges every function", @gc, "do: judged_from == 0 or Enum.any?",
     "do: judged_from != :never or Enum.any?", 0},
    {"weak: in-run boundary not set", @gc, "judging = put_in(state.gc[:judged_from], State.cell_floor(pin))",
     "judging = put_in(state.gc[:judged_from], 0)", 0},
    {"weak: no second pass for functions", @gc, "{{_, _, _, %{weak_functions: true}}, _read} ->",
     "{{_, _, _, %{weak_functions: :never}}, _read} ->", 0},
    {"weak: metatable of a weak table not traced", @gc, "{[table.metatable | rest], marks}, fn {key, value}, acc ->",
     "{rest, marks}, fn {key, value}, acc ->", 0},
    {"weak: weak-valued keys not traced", @gc, "weak_slot(value, floor, {[key | rest], marks})",
     "weak_slot(value, floor, {rest, marks})", 0},
    {"weak: ephemeron value traced at once", @gc, "if marked?(key, marks) do\n        {[value | rest], marks}",
     "if true do\n        {[value | rest], marks}", 0},
    {"weak: waiting ephemeron never released", @gc, "{Enum.reduce(ready, rest, fn {_k, v}, acc -> [v | acc] end),",
     "{(_ = ready; rest),", 0},
    {"weak: entries not cleared", @gc, "Map.update!(acc, id, &Table.drop_weak(&1, remove?, gone?))",
     "(_ = {id, remove?}; acc)", 0},
    {"auto: runs with the option off", @lua, "collect_after_call(%{gc_auto?: false}, state, _keep)",
     "collect_after_call(%{gc_auto?: :never}, state, _keep)", 0},
    {"auto: runs inside a callback", @lua, "_lua, %State{running: false} = state, keep)", "_lua, %State{} = state, keep)", 0},
    {"auto: eval of a string does not root its results", @lua, "collect_after_call(lua, new_state, results)",
     "collect_after_call(lua, new_state, [])", 0},
    {"auto: eval of a chunk does not root its results", @lua, "collect_after_call(lua, new_state, results)",
     "collect_after_call(lua, new_state, [])", 1},
    {"auto: call_function does not root its results", @lua, "name, args, results)}}", "name, args, nil)}}", 0},
    {"auto: call_function does not root its arguments", @lua, "name, args, results)}}", "name, nil, results)}}", 0},
    {"auto: call_function does not root the error", @lua, "name, args, exception)}}", "name, args, nil)}}", 0},
    {"auto: call_function! does not root its results", @lua, "func, args, ret)}}", "func, args, nil)}}", 0},
    {"auto: gc_major_pause ignored", @gc, "live * gc.major_pause", "live * 200", 0},
    {"auto: a new state is not paced", @lua, "do: GC.start_pacing(state), else: state)", "do: state, else: state)", 0},
    {"auto: gc_minor_after ignored", @gc, "if young_count(state) < minor_after do",
     "_ = minor_after\n\n    if young_count(state) < 1_000 do", 0},
    {"telemetry: freed cells miscounted", @gc, "map_size(state.upvalue_cells) - map_size(swept.upvalue_cells)", "0", 0},
    {"telemetry: exception reason carries the heap", @gc, "reason: redact_reason(kind, reason, stacktrace),",
     "reason: reason,", 0},
    {"telemetry: exception stacktrace carries arguments", @gc, "Enum.map(stacktrace, &redact_frame/1)", "stacktrace", 0}
  ]

  def run(args) do
    copy = copy_project()
    mutants = selected()
    {_, 0} = mix(copy, ["compile"])

    for {check, test_args} <- @checks do
      case mix(copy, ["test" | test_args]) do
        {_, 0} -> :ok
        {output, _} -> raise "#{check} fails before any bug is added:\n#{output}"
      end
    end

    header = ["bug" | Enum.map(@checks, &to_string(elem(&1, 0)))]
    IO.puts(Enum.join(header, "\t"))

    rows =
      for mutant <- mutants do
        row = try_mutant(copy, mutant)
        IO.puts(Enum.join(row, "\t"))
        row
      end

    with [path | _] <- args do
      File.write!(path, Enum.map([header | rows], &[Enum.join(&1, "\t"), "\n"]))
    end

    survivors = for [name | results] <- rows, "caught" not in results, do: name
    IO.puts("\n#{length(rows) - length(survivors)} of #{length(rows)} noticed by at least one check")
    Enum.each(survivors, &IO.puts("  not noticed: #{&1}"))
    File.rm_rf!(copy)
  end

  defp selected do
    only = System.get_env("ONLY", "")
    [index, count] = "SHARD" |> System.get_env("0/1") |> String.split("/") |> Enum.map(&String.to_integer/1)

    @mutants
    |> Enum.filter(&String.contains?(elem(&1, 0), only))
    |> Enum.drop(index)
    |> Enum.take_every(count)
  end

  defp copy_project do
    # Shards run side by side, each in its own OS process. mkdir! refuses a
    # directory that already exists, so none can share or delete another's.
    copy = Path.join(System.tmp_dir!(), "gc_mutants_#{System.pid()}_#{System.os_time()}")
    File.mkdir!(copy)

    for entry <- ~w(.formatter.exs mix.exs mix.lock README.md guides config lib priv tasks test deps _build),
        File.exists?(entry) do
      File.cp_r!(entry, Path.join(copy, entry))
    end

    copy
  end

  defp try_mutant(copy, {name, file, text, replacement, occurrence}) do
    path = Path.join(copy, file)
    original = File.read!(path)

    case String.split(original, text) do
      parts when length(parts) > occurrence + 1 ->
        {before, rest} = Enum.split(parts, occurrence + 1)
        File.write!(path, Enum.join(before, text) <> replacement <> Enum.join(rest, text))

        try do
          [name | results(copy)]
        after
          File.write!(path, original)
        end

      _ ->
        [name, "STALE"]
    end
  end

  defp results(copy) do
    case mix(copy, ["compile"]) do
      {_, 0} ->
        for {_, test_args} <- @checks do
          case mix(copy, ["test" | test_args]) do
            {_, 0} -> "MISSED"
            _ -> "caught"
          end
        end

      {output, _} ->
        ["DOES NOT COMPILE: " <> (output |> String.slice(-300, 300) |> String.replace("\n", " "))]
    end
  end

  defp mix(copy, args), do: System.cmd("mix", args, cd: copy, env: [{"MIX_ENV", "test"}], stderr_to_stdout: true)
end

GCMutants.run(System.argv())
