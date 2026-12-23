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
end
