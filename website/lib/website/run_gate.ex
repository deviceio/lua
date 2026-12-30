defmodule Website.RunGate do
  @moduledoc """
  Bounds what visitors' scripts cost together.

  Each script runs in a process with its own heap ceiling, which bounds one
  run but not all of them. Every page that runs one takes a slot here first, so
  no more than `:slots` run at once across the site, and one visitor holds at
  most one of them.

  A run that finds no slot free waits up to `:wait_ms`. A slot that frees goes
  to the visitor who has gone longest without one, so a visitor whose runs keep
  the slots busy goes behind the others each time. A visitor with no turn on
  record counts as last served `:fresh_credit` turns before they asked: ahead
  of anyone served since then, but not ahead of everyone, or a stream of new
  addresses would hold off every returning visitor for good.

  At most `:max_waiting_per_key` runs of one visitor wait at once, and at most
  `:max_waiting` visitors. When that many are waiting, a newcomer who is ahead
  of one of them takes its place. So that the memory page, whose requests run
  longest, cannot fill every slot, at most `:session_slots` of them are held by
  its sessions.

  While anything runs or waits, the memory of the whole VM is checked every
  `:check_ms`. Above `:kill_bytes` the largest running process is killed, and
  above `:admit_bytes` nothing new starts.

  The slot belongs to the process that acquired it, and is freed by `release/1`
  or by that process ending.

  What is only open, running nothing or waiting for a slot, holds memory too,
  so it is counted here as well, in three kinds: a `:request` being answered, a
  `:socket` connected and a `:page` (a LiveView) alive. A place belongs to the
  process that entered it, and is freed by `leave/2` or by that process ending.

  Each kind has a limit for the site. Requests have one for a single visitor
  too. An office, a class or a mobile carrier is one visitor here, so it
  applies only once the machine is under pressure: half of the site's places
  for requests are taken, or the VM is over half of `:open_bytes`. A visitor
  whose address is not known (`nil`) is held to the site's limits only.
  Nothing new is opened while the VM is above `:open_bytes` itself.

  Pages and sockets stay open, so no visitor is refused one while the site has
  room: one who holds many and does nothing would switch such a limit on for
  everybody. When the site's places for them are all taken, one is closed to
  make room. It is of the block of addresses holding the most, and of those the
  one that has sat longest unused. The block must hold two or more places than
  the newcomer's, so that two do not close each other's pages in turn, or the
  place must have been unused for `:idle_ms`. A block's `:protected` most
  recently used places are never closed within `:idle_ms` of their use. A
  block is what `:group` names, and else the visitor.

  A gate that has stopped lets the newcomer in, uncounted. One that is only
  slow is waited for, so that a busy site is not the one with no limits.
  """
  use GenServer

  require Logger

  # A gate that does no work for this long while a newcomer waits has stopped.
  # One that is working is given this long @patience times before the newcomer
  # is told the site is full.
  @enter_timeout_ms 500
  @patience 10

  @defaults [
    name: __MODULE__,
    slots: 3,
    session_slots: 2,
    max_waiting: 30,
    max_waiting_per_key: 2,
    # Many times what one run may last (2 s), so that a visitor behind several
    # busy ones is served and not turned away.
    wait_ms: 15_000,
    fresh_credit: 12,
    # How many visitors' last turns are kept, for the order of service.
    max_remembered: 10_000,
    admit_bytes: 600_000_000,
    kill_bytes: 700_000_000,
    check_ms: 20,
    open_bytes: 600_000_000,
    # What is held at once, for one visitor and for the whole site. A visitor
    # is one network address, which an office or a conference shares, so their
    # limits are many times what one person opens.
    max_open: %{
      request: %{per_key: 20, total: 150},
      socket: %{total: 1_800},
      page: %{total: 1_500}
    },
    idle_ms: 60_000,
    # How many of one block's places its use of them keeps open. Enough for the
    # people at work behind one address, and few enough that keeping the whole
    # site's places takes many blocks.
    protected: 10,
    # How long a page told there is room to come back has it kept for it.
    return_ms: 5_000
  ]

  @type kind :: :request | :socket | :page

  def limits, do: Map.new(@defaults)

  def start_link(opts) do
    opts = Keyword.merge(@defaults, opts)
    GenServer.start_link(__MODULE__, opts, name: opts[:name])
  end

  @doc """
  Takes a slot for the calling process. `key` says who is asking, and `kind`
  is `:session` for a memory page session and `:script` for anything else.

  Options:

    * `:on_queued` - `{pid, message}`, sent if there is no slot to give at once
    * `:owner` - a process the run is for: if it ends, the wait is given up
  """
  @spec acquire(term(), GenServer.server(), :script | :session, keyword()) ::
          :ok | {:error, :busy}
  def acquire(key, gate \\ __MODULE__, kind \\ :script, opts \\ []),
    do: GenServer.call(gate, {:acquire, key, kind, Map.new(opts)}, :infinity)

  @spec release(GenServer.server()) :: :ok
  def release(gate \\ __MODULE__), do: GenServer.call(gate, :release)

  @doc """
  Counts the calling process as one `kind` for `key`, until `leave/2` or its
  end. Entering twice counts once. `key` is `nil` when the visitor's address is
  not known.

  Returns `{:error, :too_many}` when `key` holds as many as one visitor may
  while the machine is under pressure, and `{:error, :full}` when the site holds
  as many as it can, or is too busy to answer. Returns `:ok` when the gate has stopped.

  Options:

    * `:via` - the process of the socket that carries a `:page`; the page counts
      for the socket's visitor, whatever `key` says
    * `:group` - the block of addresses `key` is in, by which it is decided
      whose place to close; `key` itself if not given
    * `:timeout` - how long, in milliseconds, a gate may do no work before it
      is taken to have stopped
  """
  @spec enter(kind(), term(), GenServer.server(), keyword()) :: :ok | {:error, :too_many | :full}
  def enter(kind, key, gate \\ __MODULE__, opts \\ []) do
    wait = Keyword.get(opts, :timeout, @enter_timeout_ms)
    group = key && Keyword.get(opts, :group, key)

    case GenServer.whereis(gate) do
      nil ->
        uncounted(kind)

      pid ->
        expires = now() + wait * @patience
        request = :gen_server.send_request(pid, {:enter, kind, key, group, opts[:via], expires})
        await(request, pid, kind, wait, @patience)
    end
  end

  defp await(request, pid, kind, wait, patience) do
    before = Process.info(pid, :reductions)

    case :gen_server.wait_response(request, wait) do
      {:reply, answer} ->
        answer

      {:error, _} ->
        uncounted(kind)

      :timeout ->
        stopped? = Process.info(pid, :reductions) == before

        if not stopped? and patience > 1 do
          await(request, pid, kind, wait, patience - 1)
        else
          # Takes the answer if it has just come, and otherwise sees that it
          # never arrives.
          case :gen_server.receive_response(request, 0) do
            {:reply, answer} ->
              answer

            _ when stopped? ->
              uncounted(kind)

            # The gate may yet give the place, to somebody who has gone.
            _ ->
              GenServer.cast(pid, {:leave, kind, self()})
              {:error, :full}
          end
        end
    end
  end

  defp uncounted(kind) do
    Logger.warning("RunGate did not answer; a #{kind} goes uncounted")
    :ok
  end

  @doc """
  Whether the site has places to spare for a page and its socket, so that one
  that was closed can come back without another being closed for it. A yes
  holds a place's worth of the spare for `:return_ms`, so that many pages
  asking at once are not all sent back to the last of it.
  """
  @spec room?(GenServer.server()) :: boolean()
  def room?(gate \\ __MODULE__) do
    GenServer.call(gate, :room?, @enter_timeout_ms)
  catch
    :exit, _ -> false
  end

  @doc "Gives back the calling process's place."
  @spec leave(kind(), GenServer.server()) :: :ok
  def leave(kind, gate \\ __MODULE__), do: GenServer.cast(gate, {:leave, kind, self()})

  @doc "Says that the calling process's page has just been used."
  @spec touch(GenServer.server()) :: :ok
  def touch(gate \\ __MODULE__), do: GenServer.cast(gate, {:touch, self()})

  @doc "How many of each kind are held, by `key` or by everyone."
  @spec open(GenServer.server(), term()) :: %{kind() => non_neg_integer()}
  def open(gate \\ __MODULE__, key \\ :all), do: GenServer.call(gate, {:open, key})

  @impl true
  def init(opts) do
    # Every page's and socket's place goes through this one process. At the
    # others' priority it gets no more of a busy machine than any one page
    # does, and the pages together can leave it far behind.
    Process.flag(:priority, :high)

    state =
      opts
      |> Keyword.delete(:name)
      |> Keyword.put_new(:memory, fn -> :erlang.memory(:total) end)
      |> Map.new()

    # `served` holds, for each visitor, the turn on which they last gave a slot back.
    # `places` holds what is open, `entered` finds a place by its monitor, and
    # `counts` is kept by kind, and by kind and key.
    {:ok,
     Map.merge(state, %{
       warned?: false,
       holders: %{},
       waiting: [],
       served: %{},
       turn: 0,
       checking?: false,
       places: %{},
       entered: %{},
       counts: %{},
       returning: []
     })}
  end

  @impl true
  def handle_call({:acquire, key, kind, opts}, {pid, _} = from, state) do
    with true <- state.memory.() <= state.admit_bytes,
         {:ok, state} <- make_room(state, key) do
      ref = Process.monitor(pid)
      owner_ref = if owner = opts[:owner], do: Process.monitor(owner)
      timer = Process.send_after(self(), {:give_up, ref}, state.wait_ms)

      waiter = %{
        arrived: state.turn,
        from: from,
        pid: pid,
        ref: ref,
        owner_ref: owner_ref,
        key: key,
        kind: kind,
        timer: timer
      }

      state = grant(%{state | waiting: state.waiting ++ [waiter]})

      with %{on_queued: {to, message}} <- opts,
           true <- Enum.any?(state.waiting, &(&1.ref == ref)) do
        send(to, message)
      end

      {:noreply, state}
    else
      _ -> {:reply, {:error, :busy}, state}
    end
  end

  # Nobody is waiting for the answer any more, so nothing is taken or closed.
  def handle_call({:enter, _, _, _, _, expires} = enter, from, state) do
    if now() > expires,
      do: {:reply, {:error, :full}, state},
      else: admit(enter, from, state)
  end

  # A little under the limits, so that pages coming back leave a newcomer some.
  # The memory is not read: anyone can ask this, it is slow to read while the
  # machine is busy, and entering reads it anyway.
  def handle_call(:room?, _from, state) do
    since = now() - state.return_ms
    held = Enum.take_while(state.returning, &(&1 > since))

    spare? =
      Enum.all?([:page, :socket], fn kind ->
        (count(state, kind, :all) + length(held)) * 20 < state.max_open[kind].total * 19
      end)

    {:reply, spare?, %{state | returning: if(spare?, do: [now() | held], else: held)}}
  end

  def handle_call({:open, key}, _from, state) do
    which = if key == :all, do: :all, else: {:key, key}
    {:reply, Map.new(Map.keys(state.max_open), &{&1, count(state, &1, which)}), state}
  end

  def handle_call(:release, {pid, _}, state) do
    case Map.pop(state.holders, pid) do
      {nil, _} ->
        {:reply, :ok, state}

      {holder, holders} ->
        Process.demonitor(holder.ref, [:flush])
        {:reply, :ok, grant(served(%{state | holders: holders}, holder.key))}
    end
  end

  @impl true
  def handle_cast({:leave, kind, pid}, state), do: {:noreply, vacate(state, {pid, kind})}

  # A page's use is its socket's too.
  def handle_cast({:touch, pid}, state) do
    case state.places do
      %{{^pid, :page} => page} ->
        places =
          Enum.reduce([{pid, :page}, {page.via, :socket}], state.places, fn place, places ->
            case places do
              %{^place => held} -> %{places | place => %{held | touched: now()}}
              _ -> places
            end
          end)

        {:noreply, %{state | places: places}}

      _ ->
        {:noreply, state}
    end
  end

  @impl true
  def handle_info({:give_up, ref}, state) do
    {gone, waiting} = Enum.split_with(state.waiting, &(&1.ref == ref))
    Enum.each(gone, &turn_away/1)
    {:noreply, %{state | waiting: waiting}}
  end

  def handle_info({:DOWN, ref, :process, _, _}, %{entered: entered} = state)
      when is_map_key(entered, ref),
      do: {:noreply, vacate(state, entered[ref])}

  def handle_info({:DOWN, ref, :process, pid, _}, state) do
    state =
      case state.holders do
        %{^pid => %{ref: ^ref, key: key}} ->
          served(%{state | holders: Map.delete(state.holders, pid)}, key)

        _ ->
          state
      end

    # A waiter that ended needs no answer. One whose owner ended is still there.
    {gone, waiting} = Enum.split_with(state.waiting, &(&1.ref == ref or &1.owner_ref == ref))

    Enum.each(gone, fn waiter ->
      if waiter.ref == ref, do: forget(waiter), else: turn_away(waiter)
    end)

    {:noreply, grant(%{state | waiting: waiting})}
  end

  def handle_info(:check, state) do
    state = %{state | checking?: false}

    state =
      if state.memory.() > state.kill_bytes,
        do: kill_largest(state),
        else: state

    {:noreply, grant(state)}
  end

  defp now, do: System.monotonic_time(:millisecond)

  defp warn_unknown(%{warned?: false} = state, nil) do
    Logger.warning(
      "The visitor's address is not known, so only the site's limits on open pages apply"
    )

    %{state | warned?: true}
  end

  defp warn_unknown(state, _key), do: state

  # Whether the machine is busy enough for one visitor's limit to matter.
  defp pressed?(state, kind) do
    count(state, kind, :all) >= div(state.max_open[kind].total, 2) or
      (is_integer(state.open_bytes) and state.memory.() > div(state.open_bytes, 2))
  end

  defp occupy(state, {pid, kind} = id, place) do
    ref = Process.monitor(pid)

    %{
      state
      | places: Map.put(state.places, id, Map.put(place, :ref, ref)),
        entered: Map.put(state.entered, ref, id),
        counts: tally(state.counts, kind, place, 1)
    }
  end

  defp admit({:enter, kind, key, group, via, _}, {pid, _}, state) do
    {key, group} =
      case state.places do
        %{{^via, :socket} => socket} -> {socket.key, socket.group}
        _ -> {key, group}
      end

    state = warn_unknown(state, key)
    limit = Map.fetch!(state.max_open, kind)
    place = %{key: key, group: group, via: via, touched: now()}

    full? = count(state, kind, :all) >= limit.total

    cond do
      Map.has_key?(state.places, {pid, kind}) ->
        {:reply, :ok, state}

      key != nil and is_integer(limit[:per_key]) and
        count(state, kind, {:key, key}) >= limit.per_key and pressed?(state, kind) ->
        {:reply, {:error, :too_many}, state}

      # Settled before the memory is read, which is slow while the machine is
      # busy, and a flood of these requests is when it is busiest.
      full? and kind == :request ->
        {:reply, {:error, :full}, state}

      state.memory.() > state.open_bytes ->
        {:reply, {:error, :full}, state}

      not full? ->
        {:reply, :ok, occupy(state, {pid, kind}, place)}

      true ->
        case evict(state, kind, group) do
          {:ok, state} -> {:reply, :ok, occupy(state, {pid, kind}, place)}
          :none -> {:reply, {:error, :full}, state}
        end
    end
  end

  # Closes one page or socket to make room for one of the `newcomer` block's. A
  # request is being answered, and is left to finish.
  defp evict(state, kind, newcomer) do
    mine = if newcomer, do: count(state, kind, {:group, newcomer}), else: 0
    idle_since = now() - state.idle_ms
    carrying = MapSet.new(for {{_, :page}, page} <- state.places, do: page.via)
    protected = protected(state, kind, idle_since)

    candidates =
      for {{pid, ^kind}, place} <- state.places,
          not MapSet.member?(protected, pid),
          held = if(place.group, do: count(state, kind, {:group, place.group}), else: 1),
          held >= mine + 2 or place.touched <= idle_since do
        # The block holding the most first; of their sockets, one that carries
        # no page; then the one unused the longest.
        {{-held, MapSet.member?(carrying, pid), place.touched}, pid}
      end

    case candidates do
      [] ->
        :none

      _ ->
        {_, pid} = Enum.min(candidates)
        send(pid, eviction(kind))
        {:ok, vacate(state, {pid, kind})}
    end
  end

  # Of each block, the places its use keeps open: the most recently used ones
  # among those used since `idle_since`.
  defp protected(state, kind, idle_since) do
    fresh =
      for {{pid, ^kind}, %{group: group, touched: touched}} <- state.places,
          group != nil and touched > idle_since,
          reduce: %{} do
        fresh -> Map.update(fresh, group, [{touched, pid}], &[{touched, pid} | &1])
      end

    for {_, places} <- fresh,
        {_, pid} <- places |> Enum.sort(:desc) |> Enum.take(state.protected),
        into: MapSet.new(),
        do: pid
  end

  # A page is told and says so to its visitor. A socket is closed as
  # `Phoenix.Socket` closes one that is told to disconnect.
  defp eviction(:page), do: {__MODULE__, :evicted}
  defp eviction(:socket), do: %Phoenix.Socket.Broadcast{event: "disconnect"}

  defp vacate(state, place) do
    case Map.pop(state.places, place) do
      {nil, _} ->
        state

      {%{ref: ref} = gone, places} ->
        Process.demonitor(ref, [:flush])
        {_pid, kind} = place

        %{
          state
          | places: places,
            entered: Map.delete(state.entered, ref),
            counts: tally(state.counts, kind, gone, -1)
        }
    end
  end

  defp count(state, kind, which), do: Map.get(state.counts, {kind, which}, 0)

  # A count of nothing is dropped, so that no record stays of a visitor gone.
  defp tally(counts, kind, %{key: key, group: group}, by) do
    counters =
      if key,
        do: [{kind, :all}, {kind, {:key, key}}, {kind, {:group, group}}],
        else: [{kind, :all}]

    Enum.reduce(counters, counts, fn counter, counts ->
      case Map.get(counts, counter, 0) + by do
        0 -> Map.delete(counts, counter)
        n -> Map.put(counts, counter, n)
      end
    end)
  end

  # Whether a new run of `key` may wait, dropping another visitor's if it must.
  defp make_room(%{waiting: waiting} = state, key) do
    keys = waiting |> Enum.map(& &1.key) |> Enum.uniq()

    cond do
      Enum.count(waiting, &(&1.key == key)) >= state.max_waiting_per_key ->
        :full

      key in keys or length(keys) < state.max_waiting ->
        {:ok, state}

      true ->
        last = waiting |> Enum.reverse() |> Enum.max_by(&last_turn(state, &1))

        if last_turn(state, %{key: key, arrived: state.turn}) < last_turn(state, last) do
          {gone, waiting} = Enum.split_with(waiting, &(&1.key == last.key))
          Enum.each(gone, &turn_away/1)
          {:ok, %{state | waiting: waiting}}
        else
          :full
        end
    end
  end

  # The turn on which the waiter's visitor was last served, or counts as served.
  defp last_turn(state, waiter),
    do: Map.get(state.served, waiter.key, waiter.arrived - state.fresh_credit)

  defp served(state, key) do
    turn = state.turn + 1
    served = Map.put(state.served, key, turn)

    # The older half is forgotten, so that the record stays small.
    served =
      if map_size(served) > state.max_remembered do
        served
        |> Enum.sort_by(&elem(&1, 1), :desc)
        |> Enum.take(div(state.max_remembered, 2))
        |> Map.new()
      else
        served
      end

    %{state | served: served, turn: turn}
  end

  defp turn_away(waiter) do
    Process.demonitor(waiter.ref, [:flush])
    forget(waiter)
    GenServer.reply(waiter.from, {:error, :busy})
  end

  defp forget(waiter) do
    Process.cancel_timer(waiter.timer)
    if waiter.owner_ref, do: Process.demonitor(waiter.owner_ref, [:flush])
  end

  # The next slot goes to the waiter whose visitor has gone longest without one,
  # passing over any whose visitor holds a slot, and sessions while they hold
  # all the slots they may.
  defp grant(%{waiting: []} = state), do: watch(state)

  defp grant(state) do
    held = MapSet.new(state.holders, fn {_, holder} -> holder.key end)
    sessions = Enum.count(state.holders, fn {_, holder} -> holder.kind == :session end)

    next =
      if map_size(state.holders) < state.slots and state.memory.() <= state.admit_bytes do
        state.waiting
        |> Enum.filter(fn waiter ->
          not MapSet.member?(held, waiter.key) and
            (waiter.kind != :session or sessions < state.session_slots)
        end)
        |> Enum.min_by(&last_turn(state, &1), fn -> nil end)
      end

    case next do
      nil ->
        watch(state)

      waiter ->
        forget(waiter)
        GenServer.reply(waiter.from, :ok)
        holder = %{ref: waiter.ref, key: waiter.key, kind: waiter.kind, killed?: false}

        grant(%{
          state
          | waiting: List.delete(state.waiting, waiter),
            holders: Map.put(state.holders, waiter.pid, holder)
        })
    end
  end

  defp watch(%{checking?: false, holders: holders, waiting: waiting} = state)
       when map_size(holders) > 0 or waiting != [] do
    Process.send_after(self(), :check, state.check_ms)
    %{state | checking?: true}
  end

  defp watch(state), do: state

  defp kill_largest(state) do
    case for({pid, %{killed?: false}} <- state.holders, do: pid) do
      [] ->
        state

      pids ->
        pid = Enum.max_by(pids, &size/1)
        Process.exit(pid, :kill)
        put_in(state.holders[pid].killed?, true)
    end
  end

  defp size(pid) do
    case Process.info(pid, [:memory, :binary]) do
      [memory: memory, binary: binaries] ->
        memory + (binaries |> Enum.uniq_by(&elem(&1, 0)) |> Enum.reduce(0, &(elem(&1, 1) + &2)))

      nil ->
        0
    end
  end
end
