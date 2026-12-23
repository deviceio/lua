defmodule Website.RunGate do
  @moduledoc """
  Bounds what visitors' scripts cost together.

  Each script runs in a process with its own heap ceiling, which bounds one
  run but not all of them. Every page that runs one takes a slot here first, so
  no more than `:slots` run at once across the site, and one visitor holds at
  most one of them. A run that finds no slot free waits `:wait_ms` and is then
  turned away.

  So that one visitor cannot fill the queue, at most `:max_waiting_per_key` of
  their runs wait at once. So that the memory page, whose requests run longest,
  cannot fill every slot, at most `:session_slots` of them are held by its
  sessions.

  While anything runs, the memory of the whole VM is checked every `:check_ms`.
  Above `:kill_bytes` the largest running process is killed, and above
  `:admit_bytes` nothing new starts.

  The slot belongs to the process that acquired it, and is freed by `release/1`
  or by that process ending.
  """
  use GenServer

  @defaults [
    name: __MODULE__,
    slots: 3,
    session_slots: 2,
    max_waiting: 30,
    max_waiting_per_key: 2,
    wait_ms: 750,
    admit_bytes: 600_000_000,
    kill_bytes: 700_000_000,
    check_ms: 20
  ]

  def limits, do: Map.new(@defaults)

  def start_link(opts) do
    opts = Keyword.merge(@defaults, opts)
    GenServer.start_link(__MODULE__, opts, name: opts[:name])
  end

  @doc """
  Takes a slot for the calling process. `key` says who is asking, and `kind`
  is `:session` for a memory page session and `:script` for anything else.
  """
  @spec acquire(term(), GenServer.server(), :script | :session) :: :ok | {:error, :busy}
  def acquire(key, gate \\ __MODULE__, kind \\ :script),
    do: GenServer.call(gate, {:acquire, key, kind}, :infinity)

  @spec release(GenServer.server()) :: :ok
  def release(gate \\ __MODULE__), do: GenServer.call(gate, :release)

  @impl true
  def init(opts) do
    state =
      opts
      |> Keyword.delete(:name)
      |> Keyword.put_new(:memory, fn -> :erlang.memory(:total) end)
      |> Map.new()

    {:ok, Map.merge(state, %{holders: %{}, waiting: [], checking?: false})}
  end

  @impl true
  def handle_call({:acquire, key, kind}, {pid, _} = from, state) do
    cond do
      state.memory.() > state.admit_bytes or queue_full?(state, key) ->
        {:reply, {:error, :busy}, state}

      true ->
        ref = Process.monitor(pid)
        timer = Process.send_after(self(), {:give_up, ref}, state.wait_ms)
        waiter = %{from: from, pid: pid, ref: ref, key: key, kind: kind, timer: timer}
        {:noreply, grant(%{state | waiting: state.waiting ++ [waiter]})}
    end
  end

  def handle_call(:release, {pid, _}, state) do
    case Map.pop(state.holders, pid) do
      {nil, _} ->
        {:reply, :ok, state}

      {holder, holders} ->
        Process.demonitor(holder.ref, [:flush])
        {:reply, :ok, grant(%{state | holders: holders})}
    end
  end

  @impl true
  def handle_info({:give_up, ref}, state) do
    case Enum.split_with(state.waiting, &(&1.ref == ref)) do
      {[waiter], waiting} ->
        Process.demonitor(ref, [:flush])
        GenServer.reply(waiter.from, {:error, :busy})
        {:noreply, %{state | waiting: waiting}}

      {[], _} ->
        {:noreply, state}
    end
  end

  def handle_info({:DOWN, ref, :process, pid, _}, state) do
    holders =
      case state.holders do
        %{^pid => %{ref: ^ref}} -> Map.delete(state.holders, pid)
        holders -> holders
      end

    {gone, waiting} = Enum.split_with(state.waiting, &(&1.ref == ref))
    Enum.each(gone, &Process.cancel_timer(&1.timer))

    {:noreply, grant(%{state | holders: holders, waiting: waiting})}
  end

  def handle_info(:check, state) do
    state = %{state | checking?: false}

    state =
      if state.memory.() > state.kill_bytes,
        do: kill_largest(state),
        else: state

    {:noreply, grant(state)}
  end

  defp queue_full?(state, key) do
    length(state.waiting) >= state.max_waiting or
      Enum.count(state.waiting, &(&1.key == key)) >= state.max_waiting_per_key
  end

  # Waiters are served in order, passing over any whose key already holds a slot,
  # and sessions while they hold all the slots they may.
  defp grant(%{waiting: []} = state), do: watch(state)

  defp grant(state) do
    held = MapSet.new(state.holders, fn {_, holder} -> holder.key end)
    sessions = Enum.count(state.holders, fn {_, holder} -> holder.kind == :session end)

    next =
      if map_size(state.holders) < state.slots and state.memory.() <= state.admit_bytes do
        Enum.find(state.waiting, fn waiter ->
          not MapSet.member?(held, waiter.key) and
            (waiter.kind != :session or sessions < state.session_slots)
        end)
      end

    case next do
      nil ->
        watch(state)

      waiter ->
        Process.cancel_timer(waiter.timer)
        GenServer.reply(waiter.from, :ok)
        holder = %{ref: waiter.ref, key: waiter.key, kind: waiter.kind, killed?: false}

        grant(%{
          state
          | waiting: List.delete(state.waiting, waiter),
            holders: Map.put(state.holders, waiter.pid, holder)
        })
    end
  end

  defp watch(%{checking?: false, holders: holders} = state) when map_size(holders) > 0 do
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
