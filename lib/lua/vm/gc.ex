defmodule Lua.VM.GC do
  @moduledoc """
  Generational mark-and-sweep over the VM heap.

  The heap is the three id-keyed stores on `Lua.VM.State`: `tables`,
  `upvalue_cells` and `userdata`. Nothing else ever removes entries from
  them, so without a sweep every temporary table and every closure cell a
  script creates is retained for the life of the state.

  ## Generations

  Tables, upvalue cells and userdata are numbered from one counter in
  increasing order, so the objects created since the last collection are
  exactly those numbered `state.gc.young_from` or later. A table or userdata
  has its number as its id; a cell's id pairs it with a reference (see
  `Lua.VM.State.cell_id/1`). A minor collection traces only those young objects
  and frees the unreachable ones. Its roots are:

    * the usual roots (below), traced only as far as young objects;
    * every older table written since the last collection, which
      `Lua.VM.State.put_table/3` records in `gc.remembered`;
    * every private value put since the last collection, which
      `Lua.VM.State.put_private/3` records in `gc.private_written`;
    * the value of every older upvalue cell. Cells are scanned rather than
      barriered: their values are shallow.

  Anything older is assumed live. An old table, cell or userdata that has
  become garbage is only reclaimed by a major collection, which traces the
  whole heap. A userdata payload never changes, so a minor collection does not
  read an old one again. Its cost is proportional to the young objects, the
  remembered tables' entries, the number of upvalue cells and userdata, and
  what the roots hold.

  A minor collection does not remove weak entries (see below).

  ## Weak tables

  A table is weak when its metatable's `__mode` is a string holding `k`
  (weak keys), `v` (weak values) or both, as in Lua 5.3 §2.5.2. A table,
  userdata or Lua function reached only through weak slots does not survive,
  and its entry is removed. Strings, numbers, booleans and functions written
  in Elixir are never removed. With weak keys and strong values the table is
  an ephemeron: a value is traced only once its key has been reached some
  other way, so a value that refers back to its key does not keep it.

  Only a major collection reads `__mode`; a minor one treats every table as
  strong, so what it was weakly holding grows old and waits for a major one.
  A major collection made while a script runs counts everything older than the
  running loop as reached, so it removes only entries for newer objects. A
  function has no id to say how old it is, and a frame outside the loop may
  hold it, so it is removed there only if it captured a local made since the
  loop was entered.

  A function has no heap id: it is the same function as another when the two
  terms are equal. So which functions were reached is noted only when a weak
  table holds one, by marking a second time.

  ## Pacing

  Between calls, `:auto` does nothing until `gc.minor_after` (1,000 by
  default) tables, cells and userdata have been allocated since the last
  collection, then runs a minor collection, then a major one once the heap has reached
  `gc.major_pause` percent of what was live after the last major — 200 by
  default, the pause Lua uses. The first `:auto` collection on a state is
  always major, except on one made to collect automatically (see
  `start_pacing/1`).

  While a script runs, a minor collection also waits for as many allocations
  as the last one had other things to read (`gc.wait`): old closure variables,
  remembered entries, registers, and the Elixir lists and maps that functions
  and private values hold. So the cost of each allocation stays bounded,
  whatever the heap and the host's data weigh. A loop makes the collection
  only when that many were made inside it. Otherwise a function that is called
  often would collect on every call, when the loop around it can free what all
  the calls made.

  A major collection made while a script runs keeps everything from before
  the loop that made it. It paces the collections of that run
  (`gc.run_major_at`) and leaves the threshold of the next full one, between
  calls, where the last full one put it.

  That threshold counts what the loop was made to keep, which a loop further
  out may be able to free. So a loop further out than the one that made the
  last full collection (`gc.run_major_pin`) makes its own without waiting for
  it, once half as much as the heap holds has been allocated since. For the
  same reason a loop run from inside another never leaves the outer loop's
  next check later than it was.

  ## Telemetry

  Every pass, minor or major, is one `[:lua, :gc]` span. A minor followed by
  a major is two spans. The events are documented on `Lua.gc/2`. They carry
  counts and timings only, never anything read from the heap, which is why
  the `:exception` event replaces the reason with the exception's module and
  strips the arguments out of the stacktrace.

  ## Safe points

  Live registers are threaded through the executor and dispatcher as loop
  parameters, not stored in `%State{}`, so only a running loop knows them.
  `collect/3` therefore runs only when no host entry point is in progress
  (`running` is false), and raises otherwise.

  While a script runs, the loop itself collects (`step/3`), passing its
  registers and frames as roots. It looks after whatever may have allocated,
  and frees nothing older than the `next_id` it was entered with: an older
  object may be held by Elixir code under the loop. A library function that
  calls back many times gives each call the same floor, so the calls can
  collect after each other. `collectgarbage()` has no roots of its own, so it
  asks the calling loop (`request/2`), and `Lua.gc/2` inside a callback keeps
  everything older than the callback (`collect_in_callback/4`).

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

  alias Lua.VM.Display
  alias Lua.VM.Limits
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

  # A script asked for a collection and its evaluation ended before one ran.
  def collect(%State{gc: %{requested: :major}} = state, keep, :auto, _trigger) do
    pass(state, keep, :major, :major, :explicit)
  end

  # A step still makes the full collection that is due, as it does in a loop.
  def collect(%State{gc: %{requested: :step}} = state, keep, :auto, _trigger) do
    state |> pass(keep, :minor, :minor, :explicit) |> maybe_major(keep, :explicit)
  end

  # Nothing is due, which is how most host entries under `gc: :auto` end. The
  # clauses below decide the same, but look the state up once for each number they
  # need; one match reads them all in one go, for a third of the time.
  def collect(
        %State{
          tables: tables,
          upvalue_cells: cells,
          userdata: userdata,
          next_id: next_id,
          gc: %{major_at: major_at, minor_after: minor_after, young_from: young_from}
        } = state,
        _keep,
        :auto,
        _trigger
      )
      when next_id - young_from < minor_after and map_size(tables) + map_size(cells) + map_size(userdata) < major_at do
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

  # A rough figure for one table, closure variable or userdata.
  @kilobytes_per_object 0.25

  @doc false
  # What `collectgarbage("count")` answers: an estimate from the number of
  # objects on the heap. Their contents and strings are not measured.
  @spec estimate_kilobytes(State.t()) :: float()
  def estimate_kilobytes(state), do: heap_size(state) * @kilobytes_per_object

  @doc false
  # What `collectgarbage("collect")` and `"step"` do. A library function has no
  # roots, so this leaves the collection to the check the calling loop makes when
  # the function returns. The script pays one instruction per object on the heap,
  # and for the entries of its tables as it does for other work a library
  # function does per element.
  @spec request(State.t(), :major | :step) :: State.t()
  def request(%State{} = state, mode) do
    state = charge_request(state)
    %{state | gc_at: 0, gc: %{state.gc | requested: mode}}
  end

  # Counting the entries takes a walk over the tables, so only under a budget.
  defp charge_request(%State{max_instructions: :infinity} = state), do: state

  defp charge_request(%State{tables: tables} = state) do
    entries = :maps.fold(fn _id, table, acc -> acc + entry_count(table) end, 0, tables)
    Limits.charge!(state, heap_size(state) * Limits.work_per_instruction() + entries)
  end

  defp entry_count(%Table{data: data, arr_n: arr_n}), do: map_size(data) + arr_n

  @doc false
  # A collection a callback asks for while a script runs. What the script and the
  # library functions under it hold is older than `pin`, the callback's
  # `next_id`, so every older object is kept.
  @spec collect_in_callback(State.t(), non_neg_integer(), [term()], mode()) :: State.t()
  def collect_in_callback(state, pin, keep, :minor) do
    pass(state, [young_older(state, pin) | keep], :minor, :minor, :explicit)
  end

  def collect_in_callback(state, pin, keep, :major) do
    pinned_major(state, pin, keep, :major, :explicit)
  end

  def collect_in_callback(%State{gc: gc, next_id: next_id} = state, pin, keep, :auto) do
    state =
      if major_threshold(gc) > 0 and next_id - max(gc.young_from, pin) >= gc.minor_after,
        do: pass(state, [young_older(state, pin) | keep], :minor, :auto, :explicit),
        else: state

    if major_due?(state), do: pinned_major(state, pin, keep, :auto, :explicit), else: state
  end

  @doc false
  # A collection from inside a running loop. `pin` is `next_id` as it was when the
  # loop was entered: every older object is kept, because Elixir code outside the
  # loop may refer to it. `roots` returns every value the loop and its frames
  # hold, and is only called when there is a collection to do.
  def step(%State{gc: %{requested: requested}} = state, pin, roots) when requested != nil and is_function(roots, 0) do
    state =
      case requested do
        :major -> pinned_major(state, pin, roots.(), :major, :explicit)
        :step -> collect_running(state, pin, roots.(), :explicit)
      end

    %{state | gc_at: state.next_id + state.gc.minor_after}
  end

  def step(%State{gc: gc, next_id: next_id} = state, pin, roots) when is_function(roots, 0) do
    wait = max(gc.minor_after, gc.wait)

    cond do
      owed_major?(state, pin) ->
        roots = roots.()
        state = pinned_major(state, pin, roots, :auto, :automatic)
        %{state | gc_at: next_id + max(gc.minor_after, root_size(roots, heap_size(state)))}

      next_id - max(gc.young_from, pin) >= wait ->
        state = collect_running(state, pin, roots.(), :automatic)
        %{state | gc_at: next_id + max(gc.minor_after, state.gc.wait)}

      # Too little was made in this loop for it to pay for a collection, so it
      # asks again once that can have changed. Not sooner: finding `pin` costs
      # as much as the calls are deep. A loop further out keeps its own,
      # earlier, check, and may free what this one has to leave.
      true ->
        %{state | gc_at: max(gc.young_from, pin) + wait}
    end
  end

  # Roots are values, or tuples and lists of them: a frame's registers, a
  # function's extra arguments.
  defp root_size([x | rest], n) when is_list(x), do: root_size(rest, root_size(x, n))
  defp root_size([x | rest], n) when is_tuple(x), do: root_size(rest, n + tuple_size(x))
  defp root_size([_ | rest], n), do: root_size(rest, n + 1)
  defp root_size([], n), do: n

  defp collect_running(%State{gc: %{major_at: 0, run_major_at: 0}} = state, pin, roots, trigger) do
    pinned_major(state, pin, roots, :auto, trigger)
  end

  defp collect_running(state, pin, roots, trigger) do
    young = young_older(state, pin)
    older = length(young)
    state = pass(state, [young | roots], :minor, :auto, trigger)

    # The objects this loop may not free were read too, but that is not work the
    # next one repeats.
    state = update_in(state.gc.wait, &max(&1 - older, 0))

    if major_due?(state), do: pinned_major(state, pin, roots, :auto, trigger), else: state
  end

  # A loop run from inside this one has collected everything it could, which left
  # out what this loop made before it, and set the threshold for the next full
  # collection counting that as well. So this loop collects without waiting for
  # the threshold, once enough has been made since to pay for it.
  defp owed_major?(%State{gc: gc, next_id: next_id} = state, pin) do
    pin < gc.run_major_pin and next_id - gc.major_id >= max(gc.minor_after, div(heap_size(state), 2)) and
      heap_size(state) >= gc.major_at
  end

  # A major collection while a script runs keeps everything older than `pin`,
  # whether or not anything can reach it. So it must not put off the next full
  # collection: `major_at` stays as the last full one left it, and the threshold
  # this one works out, which counts what it was made to keep, only paces the
  # collections of the run.
  defp pinned_major(%State{gc: %{major_at: major_at}} = state, pin, roots, requested_mode, trigger) do
    judging = put_in(state.gc[:judged_from], State.cell_floor(pin))
    swept = pass(judging, [older(state, pin) | roots], :major, requested_mode, trigger)

    gc = %{
      Map.delete(swept.gc, :judged_from)
      | major_at: major_at,
        run_major_at: swept.gc.major_at,
        run_major_pin: pin,
        major_id: owed_since(state, pin, swept.next_id)
    }

    %{swept | gc: gc}
  end

  # What is owed counts from the last collection that reached this far out. One
  # further in, or the same loop again, leaves the count running: otherwise a call
  # that collects every time it is made would put off the loop around it forever.
  defp owed_since(%State{gc: %{run_major_pin: last, major_id: since}}, pin, now) do
    if last == 0 or pin < last, do: now, else: since
  end

  defp major_due?(state), do: heap_size(state) >= major_threshold(state.gc)

  defp major_threshold(%{major_at: major_at, run_major_at: run_major_at}), do: max(major_at, run_major_at)

  # The young objects made before the loop was entered.
  defp young_older(%State{gc: %{young_from: young_from}}, pin) when pin <= young_from, do: []

  defp young_older(%State{gc: %{young_from: young_from}} = state, pin) do
    from = State.cell_floor(young_from)
    upto = State.cell_floor(pin)

    Enum.concat([
      for(id <- numbered(state.tables, young_from, pin), do: {:tref, id}),
      for(id <- numbered(state.userdata, young_from, pin), do: {:udref, id}),
      for({id, _} <- state.upvalue_cells, id >= from, id < upto, do: {:upvalue_cell, id})
    ])
  end

  # The ids of `map`, keyed by number, from `from` up to but not `upto`. A number
  # may name another kind of object, or nothing by now, and a run of deleted
  # cells leaves many that name nothing, so this walks whichever is shorter, the
  # numbers or the map.
  defp numbered(map, from, upto) when upto - from <= map_size(map) do
    for id <- from..(upto - 1)//1, is_map_key(map, id), do: id
  end

  defp numbered(map, from, upto), do: for({id, _} <- map, id >= from, id < upto, do: id)

  defp older(state, pin) do
    upto = State.cell_floor(pin)

    [
      for({id, _} <- state.tables, id < pin, do: {:tref, id}),
      for({id, _} <- state.upvalue_cells, id < upto, do: {:upvalue_cell, id}),
      for({id, _} <- state.userdata, id < pin, do: {:udref, id})
    ]
  end

  # Inlined into the check `gc: :auto` makes at the end of every host entry.
  @compile {:inline, young_count: 1, heap_size: 1, maybe_major: 3}
  defp young_count(%State{gc: gc, next_id: next_id}), do: next_id - gc.young_from

  defp heap_size(state), do: map_size(state.tables) + map_size(state.upvalue_cells) + map_size(state.userdata)

  defp maybe_major(state, keep, trigger) do
    if heap_size(state) >= state.gc.major_at, do: pass(state, keep, :major, :auto, trigger), else: state
  end

  defp minor(%State{gc: gc} = state, keep) do
    ctx = context(state, gc.young_from)

    remembered =
      Enum.reduce(gc.remembered, [], fn {id, true}, acc ->
        table_children(Map.fetch!(state.tables, id), acc)
      end)

    old_cell_values = for {id, value} <- state.upvalue_cells, id < ctx.cells_from, do: value

    {{tables, cells, userdata, _funs}, read} =
      drain([minor_roots(state, keep), remembered, old_cell_values], ctx, {%{}, %{}, %{}, %{}}, 0)

    dead_tables = dead_tables(state, tables)

    dead_cells =
      for {id, _} <- state.upvalue_cells, id >= ctx.cells_from, not is_map_key(cells, id), do: id

    dead_userdata =
      for {id, _} <- state.userdata, id >= gc.young_from, not is_map_key(userdata, id), do: id

    %{
      state
      | tables: Map.drop(state.tables, dead_tables),
        upvalue_cells: Map.drop(state.upvalue_cells, dead_cells),
        userdata: Map.drop(state.userdata, dead_userdata),
        gc: %{
          gc
          | young_from: state.next_id,
            remembered: %{},
            private_written: %{},
            requested: nil,
            # What the next one reads again, judged by what this one did.
            wait: read + map_size(state.userdata)
        }
    }
  end

  # The young tables that were not marked. A number may name a cell, userdata or
  # nothing by now, and a run of deleted cells leaves many that name nothing, so
  # this walks whichever is shorter, the numbers or the tables. An id that names
  # no table may be in the list; dropping it does nothing.
  defp dead_tables(%State{tables: tables, next_id: next_id, gc: %{young_from: from}}, marked)
       when next_id - from <= map_size(tables) do
    for id <- from..(next_id - 1)//1, not is_map_key(marked, id), do: id
  end

  defp dead_tables(%State{tables: tables, gc: %{young_from: from}}, marked) do
    for {id, _} <- tables, id >= from, not is_map_key(marked, id), do: id
  end

  defp major(state, keep) do
    {tables, cells, userdata, funs} = marks = mark(state, roots(state, keep), %{})
    tables = clear_weak(tables, Map.get(funs, :weak, []), marks, Map.get(state.gc, :judged_from, 0))

    live = map_size(tables) + map_size(cells) + map_size(userdata)

    %{
      state
      | tables: tables,
        upvalue_cells: cells,
        userdata: userdata,
        gc: %{
          state.gc
          | young_from: state.next_id,
            remembered: %{},
            private_written: %{},
            requested: nil,
            major_at: next_major_at(state.gc, live),
            run_major_at: 0,
            run_major_pin: 0
        }
    }
  end

  defp next_major_at(gc, live), do: max(div(live * gc.major_pause, 100), live + gc.minor_after)

  defp context(state, young_from) do
    %{
      tables: state.tables,
      cells: state.upvalue_cells,
      userdata: state.userdata,
      young_from: young_from,
      cells_from: State.cell_floor(young_from),
      # Both set only by `mark/3`: whether `__mode` is honoured, and whether
      # the Lua functions reached are being noted.
      weak?: false,
      note_functions?: false,
      judged_from: 0
    }
  end

  # Marks everything reachable from `roots` as a major collection does, weak
  # tables included. `hidden` tables count as marked already.
  defp mark(state, roots, hidden) do
    ctx = %{context(state, 0) | weak?: true, judged_from: Map.get(state.gc, :judged_from, 0)}
    start = {hidden, %{}, %{}, %{}}

    case drain([roots], ctx, start, 0) do
      {{_, _, _, %{weak_functions: true}}, _read} ->
        {marks, _read} = drain([roots], %{ctx | note_functions?: true}, start, 0)
        marks

      {marks, _read} ->
        marks
    end
  end

  # What a weak table's metatable asks for, or nil when the table is strong.
  defp weakness(%{weak?: true, tables: tables}, {:tref, id}) do
    case Map.fetch(tables, id) do
      {:ok, %Table{data: %{"__mode" => mode}}} when is_binary(mode) ->
        case {:binary.match(mode, "k") != :nomatch, :binary.match(mode, "v") != :nomatch} do
          {false, false} -> nil
          {true, false} -> :keys
          {false, true} -> :values
          {true, true} -> :both
        end

      _ ->
        nil
    end
  end

  defp weakness(_ctx, _metatable), do: nil

  # What a weak slot can lose: the values that are objects to a script. A
  # function counts only if it can be judged: while a script runs, `judged_from`
  # is the first cell made by the running loop.
  defp collectable?({:tref, _}, _), do: true
  defp collectable?({:udref, _}, _), do: true

  defp collectable?({tag, _, upvalues}, judged_from) when tag in [:lua_closure, :compiled_closure],
    do: judged_from == 0 or Enum.any?(Tuple.to_list(upvalues), &(&1 >= judged_from))

  defp collectable?(_, _), do: false

  defp marked?({:tref, id}, {tables, _, _, _}), do: is_map_key(tables, id)
  defp marked?({:udref, id}, {_, _, userdata, _}), do: is_map_key(userdata, id)

  defp marked?(function, {_, _, _, funs}) do
    case funs do
      %{noted: noted} -> noted |> Map.get(object_key(function), []) |> Enum.any?(&(&1 === function))
      _ -> false
    end
  end

  # Where to file an object. A function is not its own map key: hashing one
  # walks its whole prototype. Its captures alone would put every function that
  # captures nothing under one key, to be told apart one by one, so the key also
  # has where the function was written and how it begins.
  defp object_key({tag, proto, upvalues}) when tag in [:lua_closure, :compiled_closure],
    do: {tag, upvalues, proto.source, proto.lines, :erlang.phash2(Enum.take(proto.instructions, 8))}

  defp object_key(ref), do: ref

  # Puts on the work list the ephemeron values that waited for `object`.
  defp release(%{waiting: waiting} = funs, object, rest) do
    key = object_key(object)

    case waiting do
      %{^key => entries} ->
        {ready, waiting_on} = Enum.split_with(entries, fn {k, _v} -> k === object end)
        {Enum.reduce(ready, rest, fn {_k, v}, acc -> [v | acc] end), %{funs | waiting: Map.put(waiting, key, waiting_on)}}

      _ ->
        {rest, funs}
    end
  end

  defp release(funs, _object, rest), do: {rest, funs}

  # Marking a second time, for the weak tables that hold functions.
  defp note_function(function, rest, {tables, cells, userdata, funs} = marks) do
    if marked?(function, marks) do
      {rest, marks}
    else
      noted = Map.update(Map.get(funs, :noted, %{}), object_key(function), [function], &[function | &1])
      {rest, funs} = release(Map.put(funs, :noted, noted), function, rest)
      {rest, {tables, cells, userdata, funs}}
    end
  end

  # A marked weak table: its metatable and its strong slots go on the work list.
  # An ephemeron value whose key has not been reached waits under that key.
  defp drain_weak(table, id, mode, rest, ctx, {tables, cells, userdata, funs}, n) do
    funs = Map.update(funs, :weak, [{id, mode}], &[{id, mode} | &1])
    marks = {tables, cells, userdata, funs}

    floor = ctx.judged_from

    {rest, {tables, cells, userdata, funs}} =
      List.foldl(Table.pairs(table), {[table.metatable | rest], marks}, fn {key, value}, acc ->
        weak_entry(mode, key, value, floor, acc)
      end)

    drain(rest, ctx, {tables, cells, userdata, funs}, n)
  end

  defp weak_entry(:both, key, value, floor, acc), do: weak_slot(value, floor, weak_slot(key, floor, acc))

  defp weak_entry(:values, key, value, floor, {rest, marks}), do: weak_slot(value, floor, {[key | rest], marks})

  defp weak_entry(:keys, key, value, floor, {rest, marks}) do
    if collectable?(key, floor) do
      {tables, cells, userdata, funs} = marks = note_weak(key, marks)

      if marked?(key, marks) do
        {[value | rest], marks}
      else
        waiting = Map.update(Map.get(funs, :waiting, %{}), object_key(key), [{key, value}], &[{key, value} | &1])
        {rest, {tables, cells, userdata, Map.put(funs, :waiting, waiting)}}
      end
    else
      {[key, value | rest], marks}
    end
  end

  # A weak slot is not traced, unless it holds something that is never removed:
  # an Elixir function there keeps what it captured.
  defp weak_slot(value, floor, {rest, marks}) do
    if collectable?(value, floor), do: {rest, note_weak(value, marks)}, else: {[value | rest], marks}
  end

  defp note_weak({tag, _, _}, {tables, cells, userdata, funs}) when tag in [:lua_closure, :compiled_closure],
    do: {tables, cells, userdata, Map.put(funs, :weak_functions, true)}

  defp note_weak(_value, marks), do: marks

  # Removes from each marked weak table the entries whose weak side did not
  # survive.
  defp clear_weak(tables, weak, marks, floor) do
    gone? = fn value -> collectable?(value, floor) and not marked?(value, marks) end

    List.foldl(weak, tables, fn {id, mode}, acc ->
      remove? =
        case mode do
          :keys -> fn key, _value -> gone?.(key) end
          :values -> fn _key, value -> gone?.(value) end
          :both -> fn key, value -> gone?.(key) or gone?.(value) end
        end

      Map.update!(acc, id, &Table.drop_weak(&1, remove?, gone?))
    end)
  end

  defp roots(state, keep), do: roots(state, state.private, keep)

  # A private value put before the last collection refers only to objects that
  # are old by now. Before the first one there is no such thing as old.
  defp minor_roots(%{gc: %{young_from: 0}} = state, keep), do: roots(state, keep)

  defp minor_roots(%{gc: %{private_written: written}, private: private} = state, keep),
    do: roots(state, Map.take(private, Map.keys(written)), keep)

  defp roots(state, private, keep) do
    [
      state.g_ref,
      Map.values(state.metatables),
      # Keys and values one by one: the map could pass for a struct, and an
      # entry for a tagged reference, by what its key happens to be.
      :maps.fold(fn key, value, acc -> [key, value | acc] end, [], private),
      for({_register, id} <- state.open_upvalues, do: {:upvalue_cell, id}),
      file_roots(state),
      keep
    ]
  end

  # The files a script reaches without holding them: the standard three, and the
  # current input and output.
  defp file_roots(%{cold: %{files: %{std: std, input: input, output: output}}}), do: [input, output | Tuple.to_list(std)]

  defp file_roots(_state), do: []

  # How many roots `snapshot/2` traces one by one. Each is a walk of its own.
  @snapshot_roots 12

  # Not public API: the project's website draws the heap from this.
  @doc false
  # A read-only picture of the heap. It collects nothing and changes nothing.
  #
  #   * `:hide_below` - tables with a smaller id are left out, which is how a
  #     caller hides the standard library (`state.next_id` right after
  #     `Lua.new/1`).
  #   * `:keep` - extra roots, as for `Lua.gc/2`.
  #   * `:max_nodes` - above this many objects only the totals and roots are
  #     returned.
  #
  # An object is `{:table, id}`, `{:userdata, id}` or `{:cell, id}`.
  @spec snapshot(State.t(), keyword()) :: map()
  def snapshot(%State{} = state, opts \\ []) do
    hide_below = Keyword.get(opts, :hide_below, 0)
    # Without the display wrappers. A wrapper's preview may name objects its value
    # no longer reaches, and it uses up how deep `direct/2` looks.
    keep = opts |> Keyword.get(:keep, []) |> Enum.map(&Display.unwrap/1)
    max_nodes = Keyword.get(opts, :max_nodes, 300)
    max_edges = Keyword.get(opts, :max_edges, 600)
    live = reached(state, roots(state, keep), %{})

    objects =
      for(id <- Map.keys(state.tables), id >= hide_below, do: {:table, id}) ++
        for(id <- Map.keys(state.upvalue_cells), do: {:cell, id}) ++
        for(id <- Map.keys(state.userdata), do: {:userdata, id})

    counts =
      Enum.reduce(objects, %{}, fn object, acc ->
        Map.update(acc, {generation(state, object), reached?(live, object)}, 1, &(&1 + 1))
      end)

    truncated? = length(objects) > max_nodes
    drawn = if truncated?, do: [], else: Enum.sort(objects)
    shown = Map.new(drawn, &{&1, true})

    nodes =
      Enum.map(drawn, fn object ->
        %{
          id: object,
          generation: generation(state, object),
          reachable?: reached?(live, object),
          remembered?: remembered?(state, object),
          entries: entries(state, object)
        }
      end)

    # A table's keys keep their objects alive as its values do. One edge for
    # each pair of objects, however many entries make the reference.
    references =
      for from <- drawn,
          {key, value} <- entries(state, from),
          to <- direct(state, key) ++ direct(state, value),
          is_map_key(shown, to),
          do: %{from: from, to: to, key: key}

    {edges, omitted} = references |> Enum.uniq_by(&{&1.from, &1.to}) |> Enum.split(max_edges)

    %{
      totals: %{
        young: Map.get(counts, {:young, true}, 0),
        old: Map.get(counts, {:old, true}, 0),
        dead_young: Map.get(counts, {:young, false}, 0),
        dead_old: Map.get(counts, {:old, false}, 0),
        remembered: map_size(state.gc.remembered),
        hidden: map_size(state.tables) - Enum.count(objects, &match?({:table, _}, &1))
      },
      pacing: %{
        young: young_count(state),
        minor_after: state.gc.minor_after,
        heap: heap_size(state),
        next_major_at: state.gc.major_at,
        auto?: state.gc.auto?
      },
      roots: snapshot_roots(state, keep, hide_below, shown),
      nodes: nodes,
      edges: edges,
      omitted_edges: length(omitted),
      truncated?: truncated?
    }
  end

  defp reached(state, refs, hidden) do
    {tables, cells, userdata, _funs} = mark(state, refs, hidden)
    {tables, cells, userdata}
  end

  defp reached?({tables, _, _}, {:table, id}), do: is_map_key(tables, id)
  defp reached?({_, cells, _}, {:cell, ref}), do: is_map_key(cells, ref)
  defp reached?({_, _, userdata}, {:userdata, id}), do: is_map_key(userdata, id)

  defp generation(%{gc: gc}, {:cell, id}), do: if(id >= State.cell_floor(gc.young_from), do: :young, else: :old)
  defp generation(%{gc: gc}, {_kind, id}), do: if(id >= gc.young_from, do: :young, else: :old)

  defp remembered?(%{gc: gc}, {:table, id}), do: is_map_key(gc.remembered, id)
  defp remembered?(_state, _object), do: false

  # What an object holds, as `{key, value}` pairs.
  defp entries(state, {:table, id}) do
    %Table{arr: arr, data: data, metatable: metatable} = Map.fetch!(state.tables, id)

    array =
      if arr == :undefined,
        do: [],
        else: for({index, value} <- :array.sparse_to_orddict(arr), value != nil, do: {index + 1, value})

    meta = if metatable, do: [{:metatable, metatable}], else: []
    array ++ Enum.sort(data) ++ meta
  end

  defp entries(state, {:cell, id}), do: [{:value, Map.fetch!(state.upvalue_cells, id)}]
  defp entries(state, {:userdata, id}), do: [{:value, Map.fetch!(state.userdata, id)}]

  # The objects a value refers to itself, without following any of them.
  defp direct(state, value), do: direct(state, value, 3, [])

  defp direct(_state, {:tref, id}, _depth, acc), do: [{:table, id} | acc]
  defp direct(_state, {:udref, id}, _depth, acc), do: [{:userdata, id} | acc]

  defp direct(state, {tag, _proto, upvalues}, _depth, acc) when tag in [:lua_closure, :compiled_closure],
    do: Enum.reduce(Tuple.to_list(upvalues), acc, &direct_cell(state, &1, &2))

  defp direct(state, {:upvalue_cell, id}, _depth, acc), do: direct_cell(state, id, acc)

  defp direct(_state, _value, 0, acc), do: acc

  defp direct(state, fun, depth, acc) when is_function(fun),
    do: direct(state, elem(Function.info(fun, :env), 1), depth - 1, acc)

  defp direct(state, tuple, depth, acc) when is_tuple(tuple), do: direct(state, Tuple.to_list(tuple), depth, acc)
  defp direct(state, [head | tail], depth, acc), do: direct(state, tail, depth, direct(state, head, depth - 1, acc))
  # A `Lua.eval!/3` result kept by the host wraps its reference in a struct.
  defp direct(state, map, depth, acc) when is_map(map), do: direct(state, Map.values(map), depth - 1, acc)
  defp direct(_state, _value, _depth, acc), do: acc

  defp direct_cell(state, id, acc), do: if(is_map_key(state.upvalue_cells, id), do: [{:cell, id} | acc], else: acc)

  # Each global that holds something, and the `keep` values, with how many of
  # the objects not hidden each one reaches.
  defp snapshot_roots(state, keep, hide_below, shown) do
    {:tref, g_id} = state.g_ref

    named =
      for {name, value} <- entries(state, {:table, g_id}),
          is_binary(name),
          direct(state, value) != [],
          do: {{:global, name}, value}

    # A hidden table is a root only once a script hangs something on it. Each is
    # walked once, however many globals a script gives it to.
    libraries = for {_name, {:tref, id} = value} <- named, id < hide_below, uniq: true, do: value
    empty = MapSet.new(Enum.filter(libraries, &(visible_count(state, &1, hide_below) == 0)))

    globals = Enum.reject(named, fn {_name, value} -> MapSet.member?(empty, value) end)

    held = if keep == [], do: [], else: [{:keep, keep}]
    {traced, rest} = Enum.split(held ++ globals, @snapshot_roots)

    roots =
      Enum.map(traced, fn {name, value} ->
        %{
          name: name,
          objects: visible_count(state, value, hide_below),
          refs: state |> direct(value) |> Enum.filter(&is_map_key(shown, &1))
        }
      end)

    if rest == [], do: roots, else: roots ++ [%{name: {:more, length(rest)}, objects: nil, refs: []}]
  end

  # Hidden tables are walked, since a script can hang objects on them. The
  # globals table is not: every root would then reach everything.
  defp visible_count(%{g_ref: {:tref, g_id}} = state, value, hide_below) do
    {tables, cells, userdata} = reached(state, value, %{g_id => true})
    Enum.count(Map.keys(tables), &(&1 >= hide_below and &1 != g_id)) + map_size(cells) + map_size(userdata)
  end

  # Drain does not enter old objects (`id < young_from`). The remembered set and
  # the old-cell scan supply their young references.
  #
  # `n` counts the list elements and map entries read: what a collection pays for
  # beyond the objects it marks. A marked table's own are not counted, since it
  # is not read again once it is old.
  defp drain([], _ctx, marks, n), do: {marks, n}

  defp drain([{:tref, id} | rest], ctx, {tables, cells, userdata, funs} = marks, n) do
    cond do
      id < ctx.young_from or is_map_key(tables, id) ->
        drain(rest, ctx, marks, n)

      is_map_key(ctx.tables, id) ->
        table = Map.fetch!(ctx.tables, id)
        marks = {Map.put(tables, id, table), cells, userdata, funs}

        # Most tables have no metatable, and most states no ephemeron.
        if table.metatable == nil and not is_map_key(funs, :waiting),
          do: drain(push_table(table, rest), ctx, marks, n),
          else: drain_table(table, id, rest, ctx, marks, n)

      true ->
        drain(rest, ctx, marks, n)
    end
  end

  # A payload never changes, so an old one refers to nothing young.
  defp drain([{:udref, id} = ref | rest], ctx, {tables, cells, userdata, funs} = marks, n) do
    if id < ctx.young_from or is_map_key(userdata, id) or not is_map_key(ctx.userdata, id) do
      drain(rest, ctx, marks, n)
    else
      payload = Map.fetch!(ctx.userdata, id)
      {rest, funs} = release(funs, ref, rest)
      drain([payload | rest], ctx, {tables, cells, Map.put(userdata, id, payload), funs}, n)
    end
  end

  defp drain([{tag, _proto, upvalues} = function | rest], %{note_functions?: true} = ctx, marks, n)
       when tag in [:lua_closure, :compiled_closure] do
    {rest, marks} = note_function(function, rest, marks)
    drain_cells(Tuple.to_list(upvalues), rest, ctx, marks, n)
  end

  defp drain([{tag, _proto, upvalues} | rest], ctx, marks, n) when tag in [:lua_closure, :compiled_closure] do
    drain_cells(Tuple.to_list(upvalues), rest, ctx, marks, n)
  end

  defp drain([{:upvalue_cell, id} | rest], ctx, marks, n), do: drain_cells([id], rest, ctx, marks, n)

  # A function is entered once. Functions can share others without limit (each of
  # forty can hold the one below twice), so walking every path to one would not
  # finish. One is passed over only when another that captured the very same
  # terms has been entered: walking it would reach nothing new.
  defp drain([fun | rest], ctx, {tables, cells, userdata, funs} = marks, n) when is_function(fun) do
    case Function.info(fun, :env) do
      {:env, []} ->
        drain(rest, ctx, marks, n)

      {:env, env} ->
        key = fun_key(fun, env)
        seen = Map.get(funs, key, [])

        if Enum.any?(seen, &same_terms?(&1, env)) do
          drain(rest, ctx, marks, n)
        else
          drain([env | rest], ctx, {tables, cells, userdata, Map.put(funs, key, [env | seen])}, n)
        end
    end
  end

  defp drain([%{__struct__: struct} | rest], ctx, marks, n) when struct in [Lua, State] do
    drain(rest, ctx, marks, n)
  end

  defp drain([map | rest], ctx, marks, n) when is_map(map) do
    drain(push_entries(map, rest), ctx, marks, n + 2 * map_size(map))
  end

  defp drain([[] | rest], ctx, marks, n), do: drain(rest, ctx, marks, n)
  defp drain([[head | tail] | rest], ctx, marks, n), do: drain([head, tail | rest], ctx, marks, n + 1)

  defp drain([tuple | rest], ctx, marks, n) when is_tuple(tuple) do
    drain([Tuple.to_list(tuple) | rest], ctx, marks, n)
  end

  defp drain([_leaf | rest], ctx, marks, n), do: drain(rest, ctx, marks, n)

  # A table with a metatable, which may make it weak, or one that an ephemeron
  # value may be waiting for.
  defp drain_table(table, id, rest, ctx, {tables, cells, userdata, funs}, n) do
    {rest, funs} = release(funs, {:tref, id}, rest)
    marks = {tables, cells, userdata, funs}

    case weakness(ctx, table.metatable) do
      nil -> drain(push_table(table, rest), ctx, marks, n)
      mode -> drain_weak(table, id, mode, rest, ctx, marks, n)
    end
  end

  # Marks the cells with these ids, then drains what they hold along with `rest`.
  defp drain_cells([], rest, ctx, marks, n), do: drain(rest, ctx, marks, n)

  defp drain_cells([id | ids], rest, ctx, {tables, cells, userdata, funs} = marks, n) do
    cond do
      id < ctx.cells_from or is_map_key(cells, id) ->
        drain_cells(ids, rest, ctx, marks, n)

      is_map_key(ctx.cells, id) ->
        value = Map.fetch!(ctx.cells, id)
        drain_cells(ids, [value | rest], ctx, {tables, Map.put(cells, id, value), userdata, funs}, n)

      true ->
        drain_cells(ids, rest, ctx, marks, n)
    end
  end

  defp push_entries(map, rest), do: :maps.fold(fn k, v, acc -> [k, v | acc] end, rest, map)

  # A marked table's values go straight onto the work list, uncounted.
  defp push_table(%Table{arr: :undefined} = table, rest), do: push_entries(table.data, [table.metatable | rest])

  defp push_table(%Table{arr: arr} = table, rest) do
    push_entries(table.data, [table.metatable | :array.sparse_foldl(fn _i, v, acc -> [v | acc] end, rest, arr)])
  end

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
