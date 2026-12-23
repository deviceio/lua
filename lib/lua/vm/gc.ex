defmodule Lua.VM.GC do
  @moduledoc """
  Generational mark-and-sweep over the VM heap.

  The heap is the three id-keyed stores on `Lua.VM.State`: `tables`,
  `upvalue_cells` and `userdata`. Nothing else ever removes entries from
  them, so without a sweep every temporary table and every closure cell a
  script creates is retained for the life of the state.

  ## Generations

  Table ids are allocated in increasing order, so the tables created since
  the last collection are exactly those with `id >= state.gc.young_from`.
  A minor collection traces only those young tables, and the upvalue cells
  created since the last collection, and frees the unreachable ones. Its
  roots are:

    * the usual roots (below), traced only as far as young objects;
    * every older table written since the last collection, which
      `Lua.VM.State.put_table/3` records in `gc.remembered`;
    * the value of every older upvalue cell. Cells are scanned rather than
      barriered: their ids are unordered and their values are shallow.

  Anything older is assumed live. An old table, cell or userdata that has
  become garbage is only reclaimed by a major collection, which traces the
  whole heap. A minor collection's cost is proportional to the young
  objects, the remembered tables' entries and the number of upvalue cells.

  ## Pacing

  `:auto` does nothing until `gc.minor_after` (1,000 by default) tables,
  cells and userdata have been allocated since the last collection, then
  runs a minor collection, then a major one once the heap has reached
  `gc.major_pause` percent of what was live after the last major — 200 by
  default, the pause Lua uses. The first `:auto` collection on a state is
  always major, except on one made to collect automatically (see
  `start_pacing/1`).

  ## Telemetry

  Every pass, minor or major, is one `[:lua, :gc]` span. A minor followed by
  a major is two spans. The events are documented on `Lua.gc/2`. They carry
  counts and timings only, never anything read from the heap, which is why
  the `:exception` event replaces the reason with the exception's module and
  strips the arguments out of the stacktrace.

  ## Safe points

  Live registers are threaded through the executor and dispatcher as loop
  parameters, not stored in `%State{}`. A sweep while Lua frames are active
  would not see them and would free live tables. `collect/3` therefore only
  runs when no host entry point is in progress (`running` is false) —
  i.e. between top-level evaluations — and raises otherwise, including from
  an Elixir callback that Lua is running. This is also why in-Lua
  `collectgarbage("collect")` stays a no-op.

  ## Roots

  `_G`, the type metatables, private storage (keys and values), any open
  upvalue cells, and the `keep` values the caller passes. A userdata payload
  is traced when its userdata is reached. Elixir functions are traced through
  their captured environment, so a native function or `Lua.set!/3` callback
  keeps the tables it captured alive; each function is entered once, however
  many others share it. A captured `%Lua{}` or `%Lua.VM.State{}` is a stale
  snapshot and is not traced. References held only in Elixir terms outside the
  state are not roots: after a sweep they may dangle.
  """

  alias Lua.VM.State
  alias Lua.VM.Table

  # How many elements of a captured term tell one function from another.
  @outline_width 8

  @type mode :: :auto | :minor | :major
  @type trigger :: :automatic | :explicit

  @doc """
  Sets the pacing of a new state that is to collect automatically.

  A state that has never collected makes its first `:auto` collection a major
  one. Here that would be a walk of the standard library after the first call,
  repeated by every host that runs each script on the same fresh state. So the
  first one waits for the heap to have grown, as every later one does.
  """
  @spec start_pacing(State.t()) :: State.t()
  def start_pacing(%State{} = state) do
    put_in(state.gc.major_at, next_major_at(state.gc, heap_size(state)))
  end

  @doc """
  Frees the heap objects unreachable from the roots and `keep`.

  `trigger` only labels the telemetry events.
  """
  @spec collect(State.t(), [term()], mode(), trigger()) :: State.t()
  def collect(state, keep, mode, trigger \\ :explicit)

  def collect(%State{running: true}, _keep, _mode, _trigger) do
    raise ArgumentError, "Lua.gc/2 must not be called while Lua code is running"
  end

  # Nothing is due, which is how most host entries under `gc: :auto` end. The
  # clauses below decide the same, but look the state up once for each number they
  # need; one match reads them all in one go, for a third of the time.
  def collect(
        %State{
          tables: tables,
          upvalue_cells: cells,
          userdata: userdata,
          table_next_id: table_next_id,
          userdata_next_id: userdata_next_id,
          gc: %{
            major_at: major_at,
            minor_after: minor_after,
            young_from: young_from,
            old_cells: old_cells,
            userdata_from: userdata_from
          }
        } = state,
        _keep,
        :auto,
        _trigger
      )
      when table_next_id - young_from + (map_size(cells) - map_size(old_cells)) + (userdata_next_id - userdata_from) <
             minor_after and map_size(tables) + map_size(cells) + map_size(userdata) < major_at do
    state
  end

  def collect(%State{gc: %{major_at: 0}} = state, keep, :auto, trigger) do
    pass(state, keep, :major, :auto, trigger)
  end

  def collect(%State{gc: %{minor_after: minor_after}} = state, keep, :auto, trigger) do
    if young_count(state) < minor_after do
      maybe_major(state, keep, trigger)
    else
      state |> pass(keep, :minor, :auto, trigger) |> maybe_major(keep, trigger)
    end
  end

  def collect(%State{} = state, keep, mode, trigger), do: pass(state, keep, mode, mode, trigger)

  # One collection wrapped in a telemetry span. `:telemetry.span/3` cannot put
  # measurements on its start event, so the events are sent by hand, with its
  # names and units.
  defp pass(state, keep, mode, requested_mode, trigger) do
    started = System.monotonic_time()
    heap_before = heap_size(state)
    young = young_count(state)

    metadata = %{mode: mode, requested_mode: requested_mode, trigger: trigger, telemetry_span_context: make_ref()}

    :telemetry.execute(
      [:lua, :gc, :start],
      %{system_time: System.system_time(), monotonic_time: started, heap_size: heap_before, young: young},
      metadata
    )

    try do
      sweep(state, keep, mode)
    catch
      kind, reason ->
        stacktrace = __STACKTRACE__
        now = System.monotonic_time()

        :telemetry.execute(
          [:lua, :gc, :exception],
          %{duration: now - started, monotonic_time: now},
          Map.merge(metadata, %{
            kind: kind,
            reason: redact_reason(kind, reason, stacktrace),
            stacktrace: Enum.map(stacktrace, &redact_frame/1)
          })
        )

        :erlang.raise(kind, reason, stacktrace)
    else
      swept ->
        now = System.monotonic_time()
        heap_after = heap_size(swept)

        :telemetry.execute(
          [:lua, :gc, :stop],
          %{
            duration: now - started,
            monotonic_time: now,
            heap_before: heap_before,
            heap_after: heap_after,
            freed: heap_before - heap_after,
            freed_tables: map_size(state.tables) - map_size(swept.tables),
            freed_upvalues: map_size(state.upvalue_cells) - map_size(swept.upvalue_cells),
            freed_userdata: map_size(state.userdata) - map_size(swept.userdata),
            young_before: young,
            remembered: map_size(state.gc.remembered),
            next_major_at: swept.gc.major_at
          },
          metadata
        )

        swept
    end
  end

  defp sweep(state, keep, :minor), do: minor(state, keep)
  defp sweep(state, keep, :major), do: major(state, keep)

  # An error from inside a pass can hold the heap: a `KeyError` carries the map.
  defp redact_reason(:error, reason, stacktrace), do: Exception.normalize(:error, reason, stacktrace).__struct__
  defp redact_reason(_kind, _reason, _stacktrace), do: :redacted

  defp redact_frame({module, function, args, location}) when is_list(args), do: {module, function, length(args), location}

  defp redact_frame(frame), do: frame

  # Inlined into the check `gc: :auto` makes at the end of every host entry.
  @compile {:inline, young_count: 1, heap_size: 1, maybe_major: 3}
  defp young_count(%State{gc: gc} = state) do
    state.table_next_id - gc.young_from +
      (map_size(state.upvalue_cells) - map_size(gc.old_cells)) +
      (state.userdata_next_id - gc.userdata_from)
  end

  # `old_cells` records only which cells are old. Keeping their values as well would
  # hold each one until the next collection, after the script had dropped it.
  defp cell_set(cells), do: :maps.map(fn _ref, _value -> true end, cells)

  defp heap_size(state), do: map_size(state.tables) + map_size(state.upvalue_cells) + map_size(state.userdata)

  defp maybe_major(state, keep, trigger) do
    if heap_size(state) >= state.gc.major_at, do: pass(state, keep, :major, :auto, trigger), else: state
  end

  defp minor(%State{gc: gc} = state, keep) do
    ctx = context(state, gc.young_from, gc.old_cells)

    remembered =
      Enum.reduce(gc.remembered, [], fn {id, true}, acc ->
        table_children(Map.fetch!(state.tables, id), acc)
      end)

    old_cell_values = for {ref, _} <- gc.old_cells, do: Map.fetch!(state.upvalue_cells, ref)

    {tables, cells, userdata, _funs} =
      drain([roots(state, keep), remembered, old_cell_values], ctx, {%{}, %{}, %{}, %{}})

    dead_tables =
      for id <- gc.young_from..(state.table_next_id - 1)//1, not is_map_key(tables, id), do: id

    dead_cells =
      for {ref, _} <- state.upvalue_cells,
          not is_map_key(gc.old_cells, ref),
          not is_map_key(cells, ref),
          do: ref

    dead_userdata =
      for {id, _} <- state.userdata, id >= gc.userdata_from, not is_map_key(userdata, id), do: id

    %{
      state
      | tables: Map.drop(state.tables, dead_tables),
        upvalue_cells: Map.drop(state.upvalue_cells, dead_cells),
        userdata: Map.drop(state.userdata, dead_userdata),
        gc: %{
          gc
          | young_from: state.table_next_id,
            remembered: %{},
            old_cells: Map.merge(gc.old_cells, cell_set(cells)),
            userdata_from: state.userdata_next_id
        }
    }
  end

  defp major(state, keep) do
    {tables, cells, userdata, _funs} = drain([roots(state, keep)], context(state, 0, %{}), {%{}, %{}, %{}, %{}})
    live = map_size(tables) + map_size(cells) + map_size(userdata)

    %{
      state
      | tables: tables,
        upvalue_cells: cells,
        userdata: userdata,
        gc: %{
          state.gc
          | young_from: state.table_next_id,
            remembered: %{},
            old_cells: cell_set(cells),
            userdata_from: state.userdata_next_id,
            major_at: next_major_at(state.gc, live)
        }
    }
  end

  defp next_major_at(gc, live), do: max(div(live * gc.major_pause, 100), live + gc.minor_after)

  defp context(state, young_from, old_cells) do
    %{
      tables: state.tables,
      cells: state.upvalue_cells,
      userdata: state.userdata,
      young_from: young_from,
      old_cells: old_cells
    }
  end

  defp roots(state, keep) do
    [
      state.g_ref,
      Map.values(state.metatables),
      # Keys and values one by one: the map could pass for a struct, and an
      # entry for a tagged reference, by what its key happens to be.
      :maps.fold(fn key, value, acc -> [key, value | acc] end, [], state.private),
      Map.values(state.open_upvalues),
      keep
    ]
  end

  # Drain does not enter old objects (`id < young_from` or in `old_cells`).
  # The remembered set and the old-cell scan supply their young references.
  defp drain([], _ctx, marks), do: marks

  defp drain([{:tref, id} | rest], ctx, {tables, cells, userdata, funs} = marks) do
    cond do
      id < ctx.young_from or is_map_key(tables, id) ->
        drain(rest, ctx, marks)

      is_map_key(ctx.tables, id) ->
        table = Map.fetch!(ctx.tables, id)
        drain(table_children(table, rest), ctx, {Map.put(tables, id, table), cells, userdata, funs})

      true ->
        drain(rest, ctx, marks)
    end
  end

  defp drain([{:udref, id} | rest], ctx, {tables, cells, userdata, funs} = marks) do
    if is_map_key(userdata, id) or not is_map_key(ctx.userdata, id) do
      drain(rest, ctx, marks)
    else
      payload = Map.fetch!(ctx.userdata, id)
      drain([payload | rest], ctx, {tables, cells, Map.put(userdata, id, payload), funs})
    end
  end

  defp drain([{tag, _proto, upvalues} | rest], ctx, marks) when tag in [:lua_closure, :compiled_closure] do
    drain([upvalues | rest], ctx, marks)
  end

  defp drain([ref | rest], ctx, {tables, cells, userdata, funs} = marks) when is_reference(ref) do
    cond do
      is_map_key(cells, ref) or is_map_key(ctx.old_cells, ref) ->
        drain(rest, ctx, marks)

      is_map_key(ctx.cells, ref) ->
        value = Map.fetch!(ctx.cells, ref)
        drain([value | rest], ctx, {tables, Map.put(cells, ref, value), userdata, funs})

      true ->
        drain(rest, ctx, marks)
    end
  end

  # A function is entered once. Functions can share others without limit (each of
  # forty can hold the one below twice), so walking every path to one would not
  # finish. One is passed over only when another that captured the very same
  # terms has been entered: walking it would reach nothing new.
  defp drain([fun | rest], ctx, {tables, cells, userdata, funs} = marks) when is_function(fun) do
    case Function.info(fun, :env) do
      {:env, []} ->
        drain(rest, ctx, marks)

      {:env, env} ->
        key = fun_key(fun, env)
        seen = Map.get(funs, key, [])

        if Enum.any?(seen, &same_terms?(&1, env)) do
          drain(rest, ctx, marks)
        else
          drain([env | rest], ctx, {tables, cells, userdata, Map.put(funs, key, [env | seen])})
        end
    end
  end

  defp drain([%{__struct__: struct} | rest], ctx, marks) when struct in [Lua, State] do
    drain(rest, ctx, marks)
  end

  defp drain([map | rest], ctx, marks) when is_map(map) do
    drain(:maps.fold(fn k, v, acc -> [k, v | acc] end, rest, map), ctx, marks)
  end

  defp drain([[] | rest], ctx, marks), do: drain(rest, ctx, marks)
  defp drain([[head | tail] | rest], ctx, marks), do: drain([head, tail | rest], ctx, marks)

  defp drain([tuple | rest], ctx, marks) when is_tuple(tuple) do
    drain([Tuple.to_list(tuple) | rest], ctx, marks)
  end

  defp drain([_leaf | rest], ctx, marks), do: drain(rest, ctx, marks)

  # Where to look for a function already entered. A function cannot be a map key
  # itself: hashing one walks everything it captured, by every path, and cannot
  # be interrupted. So the key is its code and an outline of what it captured,
  # cut off at a fixed depth and width, and what the functions under one key
  # captured is then compared term by term, by identity. The outline is there to
  # keep those lists short; two functions that differ only below the cut share one.
  defp fun_key(fun, env), do: {fun_name(fun), Enum.map(env, &outline(&1, 2))}

  # The same terms in memory, which equal ones need not be. Comparing by value
  # would walk shared structure once for every path to it.
  defp same_terms?([a | as], [b | bs]), do: :erts_debug.same(a, b) and same_terms?(as, bs)
  defp same_terms?([], []), do: true
  defp same_terms?(_, _), do: false

  @doc false
  # A number for a wrapped function to capture, so that the outline of whatever
  # holds it shows which function it wraps and each layer of a chain of wrapped
  # functions gets a key of its own. Equal functions get equal numbers, so that
  # wrapping one twice gives one value to Lua. Different functions can get the
  # same number: it only chooses where to look, never what is passed over.
  def function_mark(fun) do
    {:env, env} = Function.info(fun, :env)
    :erlang.phash2(fun_key(fun, env), 4_294_967_296)
  end

  defp fun_name(fun) do
    {:module, module} = Function.info(fun, :module)
    {:name, name} = Function.info(fun, :name)
    {module, name}
  end

  defp outline(term, _depth) when is_reference(term) or is_number(term) or is_atom(term) or is_pid(term), do: term
  defp outline(term, _depth) when is_binary(term) and byte_size(term) <= 64, do: term
  defp outline(term, _depth) when is_bitstring(term), do: {:bits, bit_size(term)}

  defp outline(fun, depth) when is_function(fun) and depth > 0 do
    {:env, env} = Function.info(fun, :env)
    {fun_name(fun), outline_first(env, depth - 1, @outline_width)}
  end

  defp outline(tuple, depth) when is_tuple(tuple) and depth > 0 do
    first = for i <- 1..min(tuple_size(tuple), @outline_width)//1, do: outline(elem(tuple, i - 1), depth - 1)
    {tuple_size(tuple), first}
  end

  defp outline([_ | _] = list, depth) when depth > 0, do: outline_first(list, depth - 1, @outline_width)

  defp outline(map, depth) when is_map(map) and depth > 0 do
    {map_size(map), outline_entries(:maps.next(:maps.iterator(map)), depth - 1, @outline_width)}
  end

  defp outline(_term, _depth), do: :more

  defp outline_first([head | tail], depth, left) when left > 0 do
    [outline(head, depth) | outline_first(tail, depth, left - 1)]
  end

  defp outline_first(_rest, _depth, _left), do: []

  defp outline_entries({key, value, iterator}, depth, left) when left > 0 do
    [{outline(key, depth), outline(value, depth)} | outline_entries(:maps.next(iterator), depth, left - 1)]
  end

  defp outline_entries(_rest, _depth, _left), do: []

  defp table_children(%Table{arr: :undefined} = table, rest), do: [table.metatable, table.data | rest]

  defp table_children(%Table{arr: arr} = table, rest) do
    [table.metatable, table.data | :array.sparse_foldl(fn _i, v, acc -> [v | acc] end, rest, arr)]
  end
end
