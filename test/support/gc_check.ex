defmodule Lua.GCCheck do
  @moduledoc """
  An oracle for `Lua.VM.GC`, written without it so that it can disagree with it.
  It asks the collector only to run, in `collect_inside/2`.

    * `reachable/2` - breadth-first reachability. Its roots are every field of the
      state except the heap itself and the collector's records, so a field added
      to the state later is a root here whether or not the collector learns of it.
    * `invariant!/2` - what must hold of a state at any moment.
    * `collected!/4` - what must hold between a state and a collection of it.
    * `canonical/3` - the reachable graph, to compare two runs of one program.
    * `collect_inside/2` and `stress_natives/2` - a minor collection while Lua code
      is suspended, which the library itself never does. The suspended frames are
      not visible to the collector, so every object that exists beforehand is first
      made old. What the call then allocates and drops is freed with Lua frames
      live, which puts far more weight on the write barrier than collections
      between evaluations do.
  """
  alias Lua.VM.GC
  alias Lua.VM.State
  alias Lua.VM.Table

  # `open_upvalues` is a root; its values are bare cell ids, so it is read apart.
  @not_roots [:__struct__, :tables, :upvalue_cells, :userdata, :gc, :gc_at, :call_stack, :open_upvalues]

  # -- references held directly by a term ---------------------------------
  # `{:c, id}` is a closure's upvalue cell and must be in the heap. `{:named, id}` is
  # a cell named anywhere else, say in a native function's environment: it is live
  # only if the heap has one under it (a finished `gmatch` iterator keeps the name
  # of a cell that is gone).
  defp refs(term), do: refs(term, [])
  defp refs({:tref, id}, acc) when is_integer(id), do: [{:t, id} | acc]
  defp refs({:udref, id}, acc) when is_integer(id), do: [{:u, id} | acc]

  defp refs({tag, _proto, upvalues} = f, acc) when tag in [:lua_closure, :compiled_closure],
    do: Enum.reduce(Tuple.to_list(upvalues), [{:f, f} | acc], &[{:c, &1} | &2])

  defp refs({:upvalue_cell, id}, acc) when is_tuple(id), do: [{:named, id} | acc]
  defp refs(fun, acc) when is_function(fun), do: refs(elem(Function.info(fun, :env), 1), acc)
  defp refs(%s{}, acc) when s in [Lua, State], do: acc
  defp refs(map, acc) when is_map(map), do: Enum.reduce(Map.to_list(map), acc, fn {k, v}, a -> refs(v, refs(k, a)) end)
  defp refs([h | t], acc), do: refs(t, refs(h, acc))
  defp refs(tuple, acc) when is_tuple(tuple), do: refs(Tuple.to_list(tuple), acc)
  defp refs(_, acc), do: acc

  # `order`, `order_tail` and `dead` may name dead keys, which are not live references.
  defp table_refs(%Table{} = t) do
    arr = if t.arr == :undefined, do: [], else: :array.to_list(t.arr)
    refs([t.metatable, t.data, arr])
  end

  defp children(state, {:t, id}), do: table_refs(Map.fetch!(state.tables, id))
  defp children(state, {:c, id}), do: refs(Map.fetch!(state.upvalue_cells, id))
  defp children(state, {:u, id}), do: refs(Map.fetch!(state.userdata, id))

  defp children(_state, {:f, _}), do: []

  # -- weak tables, for a full collection ----------------------------------
  defp mode(state, %Table{metatable: {:tref, id}}) do
    case Map.fetch(state.tables, id) do
      {:ok, %Table{data: %{"__mode" => mode}}} when is_binary(mode) ->
        {String.contains?(mode, "k"), String.contains?(mode, "v")}

      _ ->
        {false, false}
    end
  end

  defp mode(_state, _table), do: {false, false}

  defp object?({kind, _}) when kind in [:tref, :udref], do: true
  defp object?({tag, _, _}) when tag in [:lua_closure, :compiled_closure], do: true
  defp object?(_), do: false

  defp reached?({:tref, id}, seen), do: MapSet.member?(seen, {:t, id})
  defp reached?({:udref, id}, seen), do: MapSet.member?(seen, {:u, id})
  defp reached?({_, _, _} = f, seen), do: MapSet.member?(seen, {:f, f})

  defp survives?(value, seen), do: not object?(value) or reached?(value, seen)

  # What the weak table holds strongly, given what has been reached so far.
  defp held(table, {weak_keys?, weak_values?}, seen) do
    Enum.flat_map(Table.pairs(table), fn {key, value} ->
      keep_key? = not (weak_keys? and object?(key))
      keep_value? = not (weak_values? and object?(value)) and (not weak_keys? or survives?(key, seen))
      refs([if(keep_key?, do: key), if(keep_value?, do: value)])
    end)
  end

  defp weak_walk(state, pending, seen, dangling) do
    {seen, dangling} = walk(pending, state, seen, dangling, true)

    more =
      Enum.flat_map(seen, fn
        {:t, id} ->
          table = Map.fetch!(state.tables, id)

          case mode(state, table) do
            {false, false} -> []
            mode -> held(table, mode, seen)
          end

        _ ->
          []
      end)

    case Enum.reject(more, &(MapSet.member?(seen, &1) or match?({:named, _}, &1))) do
      [] -> {seen, dangling}
      new -> weak_walk(state, new, seen, dangling)
    end
  end

  defp same_table?(before, aft, id, live) do
    table = Map.fetch!(before.tables, id)

    case mode(before, table) do
      {false, false} ->
        Map.fetch(aft.tables, id) === {:ok, table}

      {weak_keys?, weak_values?} ->
        expected =
          for {k, v} <- Table.pairs(table),
              not weak_keys? or survives?(k, live),
              not weak_values? or survives?(v, live),
              into: %{},
              do: {k, v}

        kept = Map.get(aft.tables, id)
        kept != nil and kept.metatable == table.metatable and Map.new(Table.pairs(kept)) === expected
    end
  end

  defp exists?(_state, {:f, _}), do: true
  defp exists?(state, {:t, id}), do: is_map_key(state.tables, id)
  defp exists?(state, {:u, id}), do: is_map_key(state.userdata, id)
  defp exists?(state, {:c, id}), do: is_map_key(state.upvalue_cells, id)

  defp roots(state, keep),
    do: refs([state |> Map.from_struct() |> Map.drop(@not_roots), keep], open_cells(state.open_upvalues))

  defp open_cells(open_upvalues), do: for({_register, id} <- open_upvalues, do: {:named, id})

  @doc "Returns {reachable_set, dangling_list}."
  def reachable(state, keep \\ []) do
    {seen, dangling} = walk(roots(state, keep), state, MapSet.new(), [], false)
    {objects(seen), dangling}
  end

  # Functions are noted for the weak tables; they are not objects of the heap.
  defp objects(seen), do: MapSet.reject(seen, &match?({:f, _}, &1))

  defp walk([], _s, seen, dangling, _weak?), do: {seen, dangling}

  defp walk([{:named, id} | rest], s, seen, dangling, weak?) do
    if is_map_key(s.upvalue_cells, id),
      do: walk([{:c, id} | rest], s, seen, dangling, weak?),
      else: walk(rest, s, seen, dangling, weak?)
  end

  defp walk([n | rest], s, seen, dangling, weak?) do
    cond do
      MapSet.member?(seen, n) -> walk(rest, s, seen, dangling, weak?)
      exists?(s, n) -> walk(next(s, n, weak?) ++ rest, s, MapSet.put(seen, n), dangling, weak?)
      true -> walk(rest, s, seen, [n | dangling], weak?)
    end
  end

  defp next(s, {:t, id} = n, true) do
    table = Map.fetch!(s.tables, id)
    if mode(s, table) == {false, false}, do: children(s, n), else: refs(table.metatable)
  end

  defp next(s, n, _weak?), do: children(s, n)

  # -- invariants ----------------------------------------------------------
  def invariant!(%State{} = s, keep \\ []) do
    {_, dangling} = reachable(s, keep)
    if dangling != [], do: raise("GC: live reference to a freed object: #{inspect(Enum.take(dangling, 5))}")

    young? = fn
      {:f, _} -> false
      {kind, id} when kind in [:c, :named] -> is_map_key(s.upvalue_cells, id) and id >= State.cell_floor(s.gc.young_from)
      {_kind, id} -> id >= s.gc.young_from
    end

    cell_numbers = Enum.map(Map.keys(s.upvalue_cells), &number/1)
    numbers = Enum.flat_map([s.tables, s.userdata], &Map.keys/1) ++ cell_numbers
    if numbers != Enum.uniq(numbers), do: raise("GC: two objects share a number")
    if Enum.any?(numbers, &(&1 >= s.next_id)), do: raise("GC: an object beyond the next id")

    for {id, t} <- s.tables, id < s.gc.young_from, not is_map_key(s.gc.remembered, id) do
      case Enum.filter(table_refs(t), young?) do
        [] -> :ok
        ys -> raise("GC: old table #{id} points at young #{inspect(Enum.take(ys, 3))} but is not remembered")
      end
    end

    for {id, _} <- s.gc.remembered, not is_map_key(s.tables, id), do: raise("GC: remembered table missing from the heap")
    if s.gc.young_from > s.next_id, do: raise("GC: young boundary beyond the next id")
    :ok
  end

  def collected!(before, aft, keep, mode) do
    # A minor collection reads no `__mode`.
    {seen, _} =
      if mode == :major,
        do: weak_walk(before, roots(before, keep), MapSet.new(), []),
        else: walk(roots(before, keep), before, MapSet.new(), [], false)

    live = objects(seen)

    for n <- live do
      same? =
        case n do
          {:t, id} when mode == :major -> same_table?(before, aft, id, seen)
          {:t, id} -> Map.fetch(aft.tables, id) === Map.fetch(before.tables, id)
          {:c, id} -> Map.fetch(aft.upvalue_cells, id) === Map.fetch(before.upvalue_cells, id)
          {:u, id} -> Map.fetch(aft.userdata, id) === Map.fetch(before.userdata, id)
        end

      if !same?, do: raise("GC #{mode}: live #{inspect(n)} was freed or changed")
    end

    heap = [:tables, :upvalue_cells, :userdata, :gc]
    if Map.drop(before, heap) !== Map.drop(aft, heap), do: raise("GC #{mode}: changed a field that is not the heap")

    left = map_size(aft.tables) + map_size(aft.upvalue_cells) + map_size(aft.userdata)

    if mode == :major and left != MapSet.size(live),
      do: raise("GC major: kept #{left - MapSet.size(live)} unreachable objects")

    invariant!(aft, keep)
  end

  # -- comparing two runs --------------------------------------------------
  # Ids are allocated in the same order with and without a collector, so they are compared
  # directly. A cell's id also has a part that differs from state to state, so what is compared
  # is its number.
  # Functions built by `own` are the caller's callbacks. They differ between the two
  # runs by design, so what they close over is not compared.
  def canonical(state, keep, own) do
    fields = state |> Map.from_struct() |> Map.drop(@not_roots) |> Map.drop([:instruction_count, :format_cache])
    st = %{seen: %{}, out: [], todo: [], s: state, own: own}
    st = state.open_upvalues |> Enum.sort() |> Enum.reduce(st, fn {_register, id}, st -> visit_cell(id, st) end)
    open = Map.new(state.open_upvalues, fn {register, id} -> {register, number(id)} end)
    {roots, st} = norm({fields, open, keep}, st)
    {roots, drain(st)}
  end

  defp drain(%{todo: []} = st), do: Enum.reverse(st.out)

  defp drain(%{todo: [n | rest]} = st) do
    st = %{st | todo: rest}

    value =
      case n do
        {:t, id} -> with %Table{} = t <- Map.get(st.s.tables, id, :freed), do: {t.metatable, Table.to_map(t)}
        {:u, id} -> Map.get(st.s.userdata, id, :freed)
        {:c, id} -> Map.get(st.s.upvalue_cells, id, :freed)
      end

    {v, st} = norm(value, st)
    n = with {:c, id} <- n, do: {:c, number(id)}
    drain(%{st | out: [{n, v} | st.out]})
  end

  defp number({number, _ref}), do: number

  defp visit_cell(id, st), do: if(is_map_key(st.s.upvalue_cells, id), do: visit({:c, id}, st), else: st)

  defp visit(n, st),
    do: if(is_map_key(st.seen, n), do: st, else: %{st | seen: Map.put(st.seen, n, true), todo: st.todo ++ [n]})

  defp norm({:tref, id} = r, st), do: {r, visit({:t, id}, st)}
  defp norm({:udref, id} = r, st), do: {r, visit({:u, id}, st)}

  defp norm({:upvalue_cell, id}, st) when is_tuple(id), do: {{:upvalue_cell, number(id)}, visit_cell(id, st)}

  defp norm({tag, proto, ups}, st) when tag in [:lua_closure, :compiled_closure] do
    st = ups |> Tuple.to_list() |> Enum.reduce(st, &visit_cell/2)
    {{tag, :erlang.phash2(proto), Enum.map(Tuple.to_list(ups), &number/1)}, st}
  end

  defp norm(fun, st) when is_function(fun) do
    info = Function.info(fun)
    # The number a wrapped callback captures comes from what the callback closes
    # over, which is left out below.
    info =
      if info[:module] == Lua, do: Keyword.update!(info, :env, &Enum.reject(&1, fn v -> is_integer(v) end)), else: info

    if info[:module] == __MODULE__ do
      # The wrapper made by `stress_natives/2`: compare the function it wraps.
      norm(Enum.find(info[:env], &is_function/1), st)
    else
      {env, st} = if info[:module] == st.own, do: {[], st}, else: norm(info[:env], st)
      {{:fun, info[:module], info[:name], env}, st}
    end
  end

  defp norm(%s{}, st) when s in [Lua, State], do: {:state, st}

  defp norm(map, st) when is_map(map) do
    # Keys that are functions are sorted on an image that does not hold their terms.
    pairs = map |> Map.to_list() |> Enum.sort_by(fn {k, _} -> sort_key(k) end)

    {ps, st} =
      Enum.map_reduce(pairs, st, fn {k, v}, st ->
        {k, st} = norm(k, st)
        {v, st} = norm(v, st)
        {{k, v}, st}
      end)

    {{:map, ps}, st}
  end

  defp norm([h | t], st) do
    {h, st} = norm(h, st)
    {t, st} = norm(t, st)
    {[h | t], st}
  end

  defp norm(t, st) when is_tuple(t) do
    {l, st} = norm(Tuple.to_list(t), st)
    {List.to_tuple(l), st}
  end

  defp norm(x, st), do: {x, st}
  defp sort_key({tag, p, _}) when tag in [:lua_closure, :compiled_closure], do: {tag, :erlang.phash2(p)}
  defp sort_key({:native_func, _}), do: :native
  defp sort_key(k), do: k

  # -- collecting at every native call ------------------------------------
  @doc "Wraps each native function in the state's tables so that a minor collection runs inside every call."
  def stress_natives(%Lua{state: s} = lua, opts \\ []) do
    check = Keyword.get(opts, :check, 1)
    tables = Map.new(s.tables, fn {id, t} -> {id, %{t | data: Map.new(t.data, fn {k, v} -> {k, wrap(v, check)} end)}} end)
    %{lua | state: %{s | tables: tables}}
  end

  defp wrap({:native_func, f}, check), do: {:native_func, stressed(f, check)}
  defp wrap(v, _), do: v

  defp stressed(f, check) do
    fn args, st ->
      fenced = fence(st)
      {r, st2} = f.(args, fenced)
      out = minor_inside(st2, r)
      n = Process.get(:gc_check_n, 0)
      Process.put(:gc_check_n, n + 1)

      if check > 0 and rem(n, check) == 0 do
        for id <- Map.keys(fenced.tables),
            not is_map_key(out.tables, id),
            do: raise("GC inside a call: freed table #{id} from before the call")

        for c <- Map.keys(fenced.upvalue_cells),
            not is_map_key(out.upvalue_cells, c),
            do: raise("GC inside a call: freed a cell from before the call")

        for u <- Map.keys(fenced.userdata),
            not is_map_key(out.userdata, u),
            do: raise("GC inside a call: freed userdata from before the call")

        collected!(st2, out, [r], :minor)
      end

      {r, out}
    end
  end

  @doc """
  Runs `call` on `lua`, which is suspended in a native function, and then minor-collects
  what the call allocated and left unreachable. `call` returns `{result, lua}`.
  """
  def collect_inside(%Lua{state: state} = lua, call) do
    {result, %Lua{} = returned} = call.(%{lua | state: fence(state)})
    {result, %{returned | state: minor_inside(returned.state, result)}}
  end

  # Makes every existing object old. Frees nothing.
  defp fence(%State{gc: gc} = s), do: %{s | gc: %{gc | young_from: s.next_id, remembered: %{}}}

  defp minor_inside(%State{running: running} = s, keep),
    do: %{GC.collect(%{s | running: false}, [keep], :minor) | running: running}
end
