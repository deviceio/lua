defmodule Website.GcSession do
  @moduledoc """
  One visitor's Lua state for the memory page, owned by its own process.

  The visitor's code, the collections and the reading of the heap all run here,
  so that a runaway script takes down this process and nothing else. The state
  is never copied out: the owner gets a small picture of it after each request,
  as `{:gc_session, pid, {:result, view}}`, or `{:gc_session, pid, {:ended,
  reason}}` when the session stops itself. A session stopped from outside (the
  heap limit or the time limit) is only visible to a monitor.

  The session ends with its owner, after `idle_ms` without a request, or after
  `lifetime_ms` however busy it is.

  A request waits for a slot from `Website.RunGate`. The owner is sent
  `{:gc_session, pid, :queued}` if it has to wait, `{:gc_session, pid,
  :started}` when it gets one, and `{:gc_session, pid, :busy}` when it gives up.

  This is the only module of the website that reads inside the Lua state.
  """
  use GenServer, restart: :temporary

  alias Lua.VM.GC
  alias Website.BoundedText
  alias Website.RunGate

  @registry __MODULE__.Registry
  @supervisor __MODULE__.Supervisor

  # What the site may hold at its worst, on a machine with 1 GB and no swap:
  # about 210 MB for the VM at rest, `sessions * retained_bytes` (320 MB) for
  # the states kept between requests, and `Website.RunGate`'s 3 slots times
  # `heap_words` (384 MB) for what is running. About 915 MB in all.
  @limits %{
    sessions: 10,
    sessions_per_address: 3,
    # A new session is refused while the whole VM holds more than this.
    vm_bytes: 600_000_000,
    idle_ms: 10 * 60_000,
    lifetime_ms: 30 * 60_000,
    # Lua stops itself at the deadline. The process is killed at `kill_ms`,
    # which also covers a slow collection or a long native function.
    deadline_ms: 1_500,
    kill_ms: 2_000,
    instructions: 5_000_000,
    call_depth: 200,
    string_bytes: 1_000_000,
    # Peak, in words: the process is killed past this.
    heap_words: 16_000_000,
    # What a session may still hold between requests.
    retained_bytes: 32_000_000,
    source_bytes: 20_000,
    max_nodes: 300,
    max_edges: 600,
    history: 200,
    # The collections of one request that are sent to the page.
    events: 200,
    output_lines: 200
  }

  @minor_after [100, 500, 1_000, 5_000, 50_000]
  @major_pause [100, 150, 200, 300, 500]
  @max_held 20

  def limits, do: @limits
  def minor_after_choices, do: @minor_after
  def major_pause_choices, do: @major_pause

  @doc "The processes the sessions need, for the application's supervision tree."
  def children do
    [
      {Registry, keys: :duplicate, name: @registry},
      {DynamicSupervisor, name: @supervisor, max_children: @limits.sessions}
    ]
  end

  @doc """
  Makes the collector's telemetry events reach the session that caused them. One
  handler serves every session, so a killed session leaves nothing behind.
  """
  def attach_telemetry do
    :telemetry.attach(__MODULE__, [:lua, :gc, :stop], &__MODULE__.handle_event/4, nil)
  end

  @doc false
  def handle_event(_event, measurements, metadata, _config) do
    # Telemetry runs a handler in the process that emits the event.
    if Registry.keys(@registry, self()) != [] do
      send(self(), {:gc_event, measurements, metadata})
    end
  end

  @doc """
  Starts a session owned by the calling process.

  Options: `:address` (required, any term naming where the visitor is), `:auto?`,
  `:minor_after`, `:major_pause`, and `:limits` to override some of `limits/0`.
  A threshold that is not one of the offered choices falls back to the default.
  """
  @spec start(keyword()) :: {:ok, pid()} | {:error, :busy | :too_many_from_address}
  def start(opts) do
    opts = Keyword.put(opts, :owner, self())
    limits = Map.merge(@limits, Map.new(Keyword.get(opts, :limits, [])))

    if :erlang.memory(:total) > limits.vm_bytes do
      {:error, :busy}
    else
      case DynamicSupervisor.start_child(@supervisor, {__MODULE__, opts}) do
        {:ok, pid} -> {:ok, pid}
        {:error, {:shutdown, :too_many_from_address}} -> {:error, :too_many_from_address}
        {:error, :max_children} -> {:error, :busy}
      end
    end
  end

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc "Runs `source` `times` times. `keep?` passes the last run's returned values as `:keep`."
  def run(pid, source, times, keep?), do: GenServer.cast(pid, {:run, source, times, keep?})

  @doc "Collects by hand, `:minor` or `:major`."
  def collect(pid, mode, keep?) when mode in [:minor, :major],
    do: GenServer.cast(pid, {:collect, mode, keep?})

  @doc "Ends the session."
  def stop(pid), do: DynamicSupervisor.terminate_child(@supervisor, pid)

  @impl true
  def init(opts) do
    limits = Map.merge(@limits, Map.new(Keyword.get(opts, :limits, [])))
    address = Keyword.fetch!(opts, :address)
    {:ok, _} = Registry.register(@registry, address, nil)

    # Registered first and counted second, so two starts cannot both slip under.
    if Enum.count(Registry.lookup(@registry, address), fn {pid, _} -> Process.alive?(pid) end) >
         limits.sessions_per_address do
      {:stop, {:shutdown, :too_many_from_address}}
    else
      Process.flag(:max_heap_size, %{
        size: limits.heap_words,
        kill: true,
        error_logger: false,
        include_shared_binaries: true
      })

      Process.monitor(Keyword.fetch!(opts, :owner))
      Process.send_after(self(), :expired, limits.lifetime_ms)

      {:ok, Map.put(new_state(opts, limits), :address, address), limits.idle_ms}
    end
  end

  defp drop_telemetry do
    receive do
      {:gc_event, _, _} -> drop_telemetry()
    after
      0 -> :ok
    end
  end

  defp new_state(opts, limits) do
    owner = Keyword.fetch!(opts, :owner)

    lua =
      Lua.new(
        gc: if(Keyword.get(opts, :auto?, false), do: :auto, else: :manual),
        gc_minor_after: choice(opts[:minor_after], @minor_after, 1_000),
        gc_major_pause: choice(opts[:major_pause], @major_pause, 200),
        max_call_depth: limits.call_depth,
        max_string_bytes: limits.string_bytes,
        max_instructions: limits.instructions
      )

    lua = Lua.set!(lua, [:print], print_function(self(), limits.output_lines))

    # Loading the standard library leaves a little garbage, which is not the visitor's.
    lua = Lua.gc(lua, mode: :major)
    drop_telemetry()

    %{
      owner: owner,
      limits: limits,
      lua: lua,
      # Every table that exists now belongs to the standard library.
      hide_below: lua.state.next_id,
      held: [],
      keep?: false,
      runs: 0,
      freed: 0,
      history: [],
      events: [],
      cell_names: %{},
      next_cell: 1
    }
  end

  defp choice(value, choices, default), do: if(value in choices, do: value, else: default)

  # Lines wait in the session's mailbox until the request is over. How many the
  # request has printed is counted in the Lua state: the mailbox also holds the
  # collector's events, so its length says nothing about the lines.
  defp print_function(session, max_lines) do
    fn args, lua ->
      printed = Lua.get_private!(lua, :printed)

      cond do
        printed < max_lines ->
          send(session, {:print, args |> BoundedText.join("\t", 201, &text/1) |> cut(200)})

        printed == max_lines ->
          send(session, {:print, "… output truncated"})

        true ->
          :ok
      end

      {[], Lua.put_private(lua, :printed, min(printed + 1, max_lines + 1))}
    end
  end

  @impl true
  def handle_cast({:run, source, times, keep?}, state) do
    serve(state, fn state ->
      state = %{state | keep?: keep?}

      if byte_size(source) > state.limits.source_bytes do
        {state, "The source is over #{state.limits.source_bytes} bytes."}
      else
        deadline = System.monotonic_time(:millisecond) + state.limits.deadline_ms
        run_times(state, source, times |> min(10) |> max(1), deadline)
      end
    end)
  end

  def handle_cast({:collect, mode, keep?}, state) do
    serve(state, fn state ->
      lua = Lua.gc(state.lua, mode: mode, keep: if(keep?, do: state.held, else: []))
      {events, state} = take_events(%{state | lua: lua, keep?: keep?})
      {record_collection(state, events), nil}
    end)
  end

  @impl true
  def handle_info(:timeout, state), do: finish(state, :idle)
  def handle_info(:expired, state), do: finish(state, :expired)
  def handle_info({:DOWN, _, :process, _, _}, state), do: {:stop, :normal, state}

  # A process's memory leaves out its larger binaries, which live outside its
  # heap, so those are added. One referred to twice is counted once.
  # How large a heap one collection leaves depends on the sizes it went through,
  # so a state over the limit is collected once more before it is dropped.
  defp over_retained?(limit) do
    retained_bytes() > limit and
      (:erlang.garbage_collect() and retained_bytes() > limit)
  end

  defp retained_bytes do
    [memory: memory, binary: binaries] = Process.info(self(), [:memory, :binary])
    memory + (binaries |> Enum.uniq_by(&elem(&1, 0)) |> Enum.reduce(0, &(elem(&1, 1) + &2)))
  end

  defp finish(state, reason) do
    send(state.owner, {:gc_session, self(), {:ended, reason}})
    {:stop, :normal, state}
  end

  defp serve(state, fun) do
    queued = {:gc_session, self(), :queued}
    opts = [on_queued: {state.owner, queued}, owner: state.owner]

    case RunGate.acquire(state.address, RunGate, :session, opts) do
      :ok ->
        send(state.owner, {:gc_session, self(), :started})
        reply = serve_now(state, fun)
        RunGate.release()
        reply

      {:error, :busy} ->
        send(state.owner, {:gc_session, self(), :busy})
        {:noreply, state, state.limits.idle_ms}
    end
  end

  defp serve_now(state, fun) do
    {:ok, killer} = :timer.kill_after(state.limits.kill_ms)

    lua = Lua.put_private(state.lua, :printed, 0)
    {state, error} = fun.(%{state | lua: lua, events: []})
    {view, state} = view(state)
    output = take_output()

    {:ok, :cancel} = :timer.cancel(killer)

    :erlang.garbage_collect()

    if over_retained?(state.limits.retained_bytes) do
      finish(state, :too_big)
    else
      view = Map.merge(view, %{events: state.events, output: output, error: error})
      send(state.owner, {:gc_session, self(), {:result, view}})
      {:noreply, state, state.limits.idle_ms}
    end
  end

  defp run_times(state, _source, 0, _deadline), do: {state, nil}

  defp run_times(state, source, left, deadline) do
    case deadline - System.monotonic_time(:millisecond) do
      remaining when remaining > 0 ->
        case run_once(state, source, remaining) do
          {:ok, state} ->
            run_times(state, source, left - 1, deadline)

          {:error, message} ->
            # A run that failed may have collected before it did. Its events are
            # shown, but its state is thrown away, so what it freed is not counted.
            {_events, taken} = take_events(state)
            {%{taken | freed: state.freed}, message}
        end

      _ ->
        {state,
         "Stopped: the #{state.limits.deadline_ms} ms time limit ran out before every run was done."}
    end
  end

  defp run_once(state, source, remaining_ms) do
    lua = Lua.set_deadline(state.lua, remaining_ms)
    {values, lua} = Lua.eval!(lua, source, decode: false)
    # The references alone: a display wrapper keeps a preview, which would keep
    # alive what the value no longer reaches.
    held = Enum.map(values, &Lua.unwrap/1)
    {events, state} = take_events(%{state | lua: lua, held: held, runs: state.runs + 1})

    on_heap = object_count(state)

    point = %{
      run: state.runs,
      heap: on_heap,
      without: on_heap + state.freed,
      marks: marks(events)
    }

    {:ok, %{state | history: Enum.take([point | state.history], state.limits.history)}}
  rescue
    error in [Lua.CompilerException, Lua.RuntimeException] ->
      {:error,
       error |> Exception.message() |> BoundedText.take(4_000) |> strip_ansi() |> cut(2_000)}

    error ->
      {:error, "The script failed (#{inspect(error.__struct__)})."}
  end

  # A collection by hand adds no run, so it shows on the last one.
  defp record_collection(%{history: []} = state, _events), do: state

  defp record_collection(%{history: [last | rest]} = state, events) do
    last = %{last | heap: object_count(state), marks: Enum.uniq(last.marks ++ marks(events))}
    %{state | history: [last | rest]}
  end

  defp marks(events), do: events |> Enum.map(& &1.mode) |> Enum.uniq()

  defp object_count(%{lua: %{state: vm}} = state) do
    # Counted by id: the collection at the start may have freed some of the
    # standard library's tables, so `hide_below` is not how many are left.
    tables = Enum.count(vm.tables, fn {id, _} -> id >= state.hide_below end)
    tables + map_size(vm.upvalue_cells) + map_size(vm.userdata)
  end

  # Moves the collector's events out of the mailbox and into the request's list.
  defp take_events(state, acc \\ []) do
    receive do
      {:gc_event, m, metadata} ->
        event = %{
          mode: metadata.mode,
          trigger: metadata.trigger,
          duration_us: System.convert_time_unit(m.duration, :native, :microsecond),
          heap_before: m.heap_before,
          heap_after: m.heap_after,
          freed: m.freed,
          freed_tables: m.freed_tables,
          freed_upvalues: m.freed_upvalues,
          remembered: m.remembered,
          next_major_at: m.next_major_at
        }

        take_events(%{state | freed: state.freed + m.freed}, [event | acc])
    after
      0 ->
        events = Enum.reverse(acc)
        {events, %{state | events: Enum.take(state.events ++ events, -state.limits.events)}}
    end
  end

  defp take_output(acc \\ []) do
    receive do
      {:print, line} -> take_output([line | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  # -- the picture sent to the owner ----------------------------------------

  defp view(state) do
    snapshot =
      GC.snapshot(state.lua.state,
        hide_below: state.hide_below,
        keep: if(state.keep?, do: state.held, else: []),
        max_nodes: state.limits.max_nodes,
        max_edges: state.limits.max_edges
      )

    state = name_cells(state, snapshot.nodes)
    name = &name(&1, state.cell_names)

    nodes =
      Enum.map(snapshot.nodes, fn node ->
        %{
          id: name.(node.id),
          generation: node.generation,
          reachable?: node.reachable?,
          remembered?: node.remembered?,
          size: length(node.entries),
          preview: node.entries |> Enum.take(3) |> Enum.map(&preview(&1, node.id))
        }
      end)

    edges =
      Enum.map(snapshot.edges, &%{from: name.(&1.from), to: name.(&1.to), key: key_text(&1.key)})

    roots =
      Enum.map(snapshot.roots, fn root ->
        refs = root.refs |> Enum.uniq() |> Enum.map(name)
        %{name: root_name(root.name), objects: root.objects, refs: refs}
      end)

    view = %{
      runs: state.runs,
      freed: state.freed,
      totals: snapshot.totals,
      pacing: snapshot.pacing,
      nodes: nodes,
      edges: edges,
      roots: roots,
      truncated?: snapshot.truncated?,
      omitted_edges: snapshot.omitted_edges,
      history: Enum.reverse(state.history),
      held: held(state)
    }

    {view, state}
  end

  # Cell ids are shared with tables and userdata, so they are renumbered from 1.
  # Names of collected cells are dropped, so they do not pile up run after run.
  defp name_cells(state, nodes) do
    cells = state.lua.state.upvalue_cells
    names = Map.filter(state.cell_names, fn {ref, _} -> is_map_key(cells, ref) end)

    Enum.reduce(nodes, %{state | cell_names: names}, fn
      %{id: {:cell, ref}}, state when not is_map_key(state.cell_names, ref) ->
        %{
          state
          | cell_names: Map.put(state.cell_names, ref, state.next_cell),
            next_cell: state.next_cell + 1
        }

      _node, state ->
        state
    end)
  end

  defp name({:table, id}, _cells), do: "t#{id}"
  defp name({:userdata, id}, _cells), do: "u#{id}"
  defp name({:cell, ref}, cells), do: "c#{Map.get(cells, ref, 0)}"

  # A script can return any number of values, so only the first tables are listed.
  defp held(state) do
    state.held
    |> Stream.filter(&match?({:tref, _}, &1))
    |> Stream.uniq()
    |> Stream.take(@max_held)
    |> Enum.map(fn {:tref, id} ->
      %{id: "t#{id}", alive?: is_map_key(state.lua.state.tables, id)}
    end)
  end

  defp root_name(:keep), do: ":keep"
  defp root_name({:global, name}), do: name |> printable() |> cut(24)
  defp root_name({:more, count}), do: "#{count} more"

  defp preview({_key, value}, {:cell, _}), do: cut(text(value), 24)
  defp preview({key, value}, _id), do: "#{key_text(key)} = #{cut(text(value), 24)}"

  defp key_text(:metatable), do: "metatable"
  defp key_text(:value), do: "value"
  defp key_text(key), do: cut(text(key), 24)

  defp text(nil), do: "nil"
  defp text(value) when is_boolean(value), do: to_string(value)
  defp text(value) when is_binary(value), do: printable(value)
  defp text(value) when is_integer(value), do: Integer.to_string(value)
  defp text(value) when is_float(value), do: Float.to_string(value)
  defp text(value) when value in [:inf, :neg_inf, :nan], do: Lua.VM.Value.to_string(value)
  defp text({:tref, id}), do: "t#{id}"
  defp text({:udref, id}), do: "u#{id}"
  defp text(_value), do: "function"

  # The page is sent as JSON, which a Lua string of arbitrary bytes would break.
  defp printable(binary) do
    if String.valid?(binary),
      do: binary,
      else: binary |> :binary.part(0, min(byte_size(binary), 40)) |> inspect()
  end

  # Bounded in bytes, not characters: one character can be any number of them.
  # The result is valid UTF-8 whatever the script put in the text, and only its
  # start is read, however long it is.
  defp cut(text, max_bytes) do
    head = text |> BoundedText.take(max_bytes + 4) |> String.replace_invalid()

    if byte_size(text) <= max_bytes + 4 and byte_size(head) <= max_bytes,
      do: head,
      else:
        String.replace_invalid(binary_part(head, 0, min(byte_size(head), max_bytes)), "") <> "…"
  end

  defp strip_ansi(text), do: String.replace(text, ~r/\e\[[\d;]*[\x40-\x7E]/, "")
end
