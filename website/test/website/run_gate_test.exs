defmodule Website.RunGateTest do
  use ExUnit.Case, async: true

  alias Website.RunGate

  defp gate(opts) do
    name = :"gate#{System.unique_integer([:positive])}"
    start_supervised!({RunGate, Keyword.merge([name: name, wait_ms: 20], opts)})
    name
  end

  # A process that takes a slot, says how that went, and holds it until told.
  defp hold(gate, key, padding \\ 0, kind \\ :script) do
    test = self()

    pid =
      spawn(fn ->
        padding = List.duplicate(0, padding)
        send(test, {:acquired, self(), RunGate.acquire(key, gate, kind)})

        receive do
          :release ->
            RunGate.release(gate)
            send(test, {:released, self(), length(padding)})
            Process.sleep(:infinity)
        end
      end)

    on_exit(fn -> Process.exit(pid, :kill) end)
    pid
  end

  defp acquired(pid) do
    assert_receive {:acquired, ^pid, result}, 1_000
    result
  end

  test "no more run at once than there are slots" do
    gate = gate(slots: 2)
    first = hold(gate, :a)
    assert acquired(first) == :ok
    assert acquired(hold(gate, :b)) == :ok
    assert acquired(hold(gate, :c)) == {:error, :busy}

    send(first, :release)
    assert_receive {:released, ^first, _}
    assert acquired(hold(gate, :d)) == :ok
  end

  test "a waiting run gets the slot of one that ends" do
    gate = gate(slots: 1, wait_ms: 1_000)
    first = hold(gate, :a)
    assert acquired(first) == :ok
    second = hold(gate, :b)
    refute_receive {:acquired, ^second, _}, 30

    Process.exit(first, :kill)
    assert acquired(second) == :ok
  end

  test "one visitor holds at most one slot, and others pass them by" do
    gate = gate(slots: 3)
    assert acquired(hold(gate, :a)) == :ok
    again = hold(gate, :a)
    assert acquired(hold(gate, :b)) == :ok
    assert acquired(again) == {:error, :busy}
  end

  test "one visitor has only so many runs waiting, and leaves room for others" do
    gate = gate(slots: 2, max_waiting: 4, max_waiting_per_key: 2, wait_ms: 1_000)
    first = hold(gate, :a)
    assert acquired(first) == :ok

    waiting = [hold(gate, :a), hold(gate, :a)]
    Enum.each(waiting, fn pid -> refute_receive {:acquired, ^pid, _}, 20 end)
    for _ <- 1..3, do: assert(acquired(hold(gate, :a)) == {:error, :busy})

    assert acquired(hold(gate, :b)) == :ok
  end

  test "memory page sessions leave a slot for other runs" do
    gate = gate(slots: 3, session_slots: 2)
    first = hold(gate, :a, 0, :session)
    assert acquired(first) == :ok
    assert acquired(hold(gate, :b, 0, :session)) == :ok
    assert acquired(hold(gate, :c, 0, :session)) == {:error, :busy}
    assert acquired(hold(gate, :d)) == :ok
  end

  test "nothing new starts while the VM is short of memory" do
    gate = gate(admit_bytes: 100, memory: fn -> 101 end)
    assert acquired(hold(gate, :a)) == {:error, :busy}
  end

  test "a waiting run does not start while the VM is short of memory" do
    memory = :atomics.new(1, [])

    gate =
      gate(
        slots: 1,
        wait_ms: 200,
        admit_bytes: 100,
        kill_bytes: 1_000,
        check_ms: 5,
        memory: fn -> :atomics.get(memory, 1) end
      )

    first = hold(gate, :a)
    assert acquired(first) == :ok
    second = hold(gate, :b)
    refute_receive {:acquired, ^second, _}, 20

    :atomics.put(memory, 1, 101)
    send(first, :release)
    assert_receive {:released, ^first, _}
    assert acquired(second) == {:error, :busy}
  end

  test "the largest run is killed when the VM grows past the threshold" do
    memory = :atomics.new(1, [])

    gate =
      gate(
        admit_bytes: 100,
        kill_bytes: 100,
        check_ms: 5,
        memory: fn -> :atomics.get(memory, 1) end
      )

    small = hold(gate, :a)
    large = hold(gate, :b, 100_000)
    assert acquired(small) == :ok
    assert acquired(large) == :ok
    ref = Process.monitor(large)

    :atomics.put(memory, 1, 101)
    assert_receive {:DOWN, ^ref, :process, ^large, :killed}, 1_000
  end

  # Waits until the gate has this many runs waiting.
  defp waiting(gate, count, tries \\ 200) do
    case :sys.get_state(gate).waiting do
      list when length(list) == count -> Enum.map(list, & &1.key)
      _ when tries > 0 -> waiting(gate, count, tries - 1, Process.sleep(5))
    end
  end

  defp waiting(gate, count, tries, :ok), do: waiting(gate, count, tries)

  defp queue(gate, key, count) do
    pid = hold(gate, key)
    waiting(gate, count)
    pid
  end

  defp finish(holder) do
    send(holder, :release)
    assert_receive {:released, ^holder, _}
  end

  test "a freed slot goes to a visitor who has had none, then to the least recently served" do
    gate = gate(slots: 1, wait_ms: 5_000)

    for key <- [:a, :b] do
      pid = hold(gate, key)
      assert acquired(pid) == :ok
      finish(pid)
    end

    running = hold(gate, :x)
    assert acquired(running) == :ok

    b = queue(gate, :b, 1)
    a = queue(gate, :a, 2)
    fresh = queue(gate, :fresh, 3)

    # :fresh has had no turn, and :a's last one is older than :b's.
    for {finished, next} <- [{running, fresh}, {fresh, a}, {a, b}] do
      finish(finished)
      assert acquired(next) == :ok
    end
  end

  test "a visitor who keeps asking goes behind everyone each time" do
    gate = gate(slots: 1, wait_ms: 5_000)
    first = hold(gate, :flood)
    assert acquired(first) == :ok

    again = queue(gate, :flood, 1)
    victim = queue(gate, :victim, 2)

    finish(first)
    assert acquired(victim) == :ok
    refute_received {:acquired, ^again, _}
  end

  test "newcomers who arrive one after another do not hold off a returning visitor" do
    gate = gate(slots: 1, wait_ms: 5_000, fresh_credit: 1)

    for key <- [:victim, :b, :c] do
      pid = hold(gate, key)
      assert acquired(pid) == :ok
      finish(pid)
    end

    running = hold(gate, :x)
    assert acquired(running) == :ok

    newcomer = queue(gate, :new, 1)
    victim = queue(gate, :victim, 2)

    finish(running)
    assert acquired(victim) == :ok
    refute_received {:acquired, ^newcomer, _}
  end

  test "when the queue is full, a newcomer takes the place of one served more recently" do
    gate = gate(slots: 1, max_waiting: 2, wait_ms: 5_000)

    served = hold(gate, :served)
    assert acquired(served) == :ok
    finish(served)

    running = hold(gate, :x)
    assert acquired(running) == :ok
    first = queue(gate, :a, 1)
    second = queue(gate, :served, 2)

    fresh = hold(gate, :fresh)
    assert acquired(second) == {:error, :busy}
    assert waiting(gate, 2) == [:a, :fresh]

    # Nobody left in the queue is behind a newcomer.
    assert acquired(hold(gate, :late)) == {:error, :busy}

    finish(running)
    assert acquired(first) == :ok
    finish(first)
    assert acquired(fresh) == :ok
  end

  test "several runs of one visitor take one place in the queue" do
    gate = gate(slots: 1, max_waiting: 2, max_waiting_per_key: 2, wait_ms: 5_000)
    assert acquired(hold(gate, :x)) == :ok
    queue(gate, :flood, 1)
    queue(gate, :flood, 2)
    queue(gate, :victim, 3)
  end

  test "a run that has to wait is told so, and one that does not is not" do
    gate = gate(slots: 1, wait_ms: 50)
    opts = [on_queued: {self(), :queued}]

    assert RunGate.acquire(:a, gate, :script, opts) == :ok
    refute_received :queued

    task = Task.async(fn -> RunGate.acquire(:b, gate, :script, opts) end)
    assert_receive :queued
    assert Task.await(task) == {:error, :busy}
  end

  test "a waiting run that is killed, or crashes, leaves the queue" do
    gate = gate(slots: 1, wait_ms: 5_000)
    first = hold(gate, :a)
    assert acquired(first) == :ok

    for {reason, key} <- [{:kill, :b}, {:crash, :c}] do
      waiter = queue(gate, key, 1)
      Process.exit(waiter, reason)
      assert waiting(gate, 0) == []
    end

    Process.exit(first, :crash)
    assert acquired(hold(gate, :d)) == :ok
  end

  test "a wait is given up when the process it is for ends" do
    gate = gate(slots: 1, wait_ms: 5_000)
    assert acquired(hold(gate, :a)) == :ok

    owner = spawn(fn -> Process.sleep(:infinity) end)
    task = Task.async(fn -> RunGate.acquire(:b, gate, :session, owner: owner) end)
    waiting(gate, 1)

    Process.exit(owner, :kill)
    assert Task.await(task) == {:error, :busy}
    assert waiting(gate, 0) == []
  end

  test "only so many visitors' turns are remembered" do
    gate = gate(slots: 1, max_remembered: 4)

    for key <- 1..20 do
      assert RunGate.acquire(key, gate) == :ok
      assert RunGate.release(gate) == :ok
    end

    served = :sys.get_state(gate).served
    assert map_size(served) <= 4
    assert Map.has_key?(served, 20)
  end
end
