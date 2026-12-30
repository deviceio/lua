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
  `:socket` connected and a `:page` (a LiveView) alive. Each kind has a limit
  for one visitor and one for the site, and nothing new is opened while the VM
  is above `:open_bytes`. A place belongs to the process that entered it, and
  is freed by `leave/2` or by that process ending.
  """
  use GenServer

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
      socket: %{per_key: 60, total: 1_200},
      page: %{per_key: 50, total: 1_000}
    }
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
  Counts the calling process as one more `kind` held by `key`, until `leave/2`
  or its end. Entering a kind twice counts once.

  With `via: pid`, the key that `pid` entered its socket with counts, in place
  of `key`: a page is held by the address its socket is connected from.
  """
  @spec enter(kind(), term(), GenServer.server(), keyword()) ::
          :ok | {:error, :too_many | :full}
  def enter(kind, key, gate \\ __MODULE__, opts \\ []),
    do: GenServer.call(gate, {:enter, kind, key, opts[:via]})

  @spec leave(kind(), GenServer.server()) :: :ok
  def leave(kind, gate \\ __MODULE__), do: GenServer.call(gate, {:leave, kind})

  @doc "How many of each kind are held, by `key` or by everyone."
  @spec open(GenServer.server(), term()) :: %{kind() => non_neg_integer()}
  def open(gate \\ __MODULE__, key \\ :all), do: GenServer.call(gate, {:open, key})

  @impl true
  def init(opts) do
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
       holders: %{},
       waiting: [],
       served: %{},
       turn: 0,
       checking?: false,
       places: %{},
       entered: %{},
       counts: %{}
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

  def handle_call({:enter, kind, key, via}, {pid, _}, state) do
    key =
      case state.places do
        %{{^via, :socket} => socket} -> socket.key
        _ -> key
      end

    limit = Map.fetch!(state.max_open, kind)

    cond do
      Map.has_key?(state.places, {pid, kind}) ->
        {:reply, :ok, state}

      count(state, kind, {:key, key}) >= limit.per_key ->
        {:reply, {:error, :too_many}, state}

      count(state, kind, :all) >= limit.total or state.memory.() > state.open_bytes ->
        {:reply, {:error, :full}, state}

      true ->
        ref = Process.monitor(pid)

        {:reply, :ok,
         %{
           state
           | places: Map.put(state.places, {pid, kind}, %{ref: ref, key: key}),
             entered: Map.put(state.entered, ref, {pid, kind}),
             counts: tally(state.counts, kind, key, 1)
         }}
    end
  end

  def handle_call({:leave, kind}, {pid, _}, state),
    do: {:reply, :ok, vacate(state, {pid, kind})}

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

  defp vacate(state, place) do
    case Map.pop(state.places, place) do
      {nil, _} ->
        state

      {%{ref: ref, key: key}, places} ->
        Process.demonitor(ref, [:flush])
        {_pid, kind} = place

        %{
          state
          | places: places,
            entered: Map.delete(state.entered, ref),
            counts: tally(state.counts, kind, key, -1)
        }
    end
  end

  defp count(state, kind, which), do: Map.get(state.counts, {kind, which}, 0)

  # A count of nothing is dropped, so that no record stays of a visitor gone.
  defp tally(counts, kind, key, by) do
    Enum.reduce([{kind, :all}, {kind, {:key, key}}], counts, fn counter, counts ->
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
