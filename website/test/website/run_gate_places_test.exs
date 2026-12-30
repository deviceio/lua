defmodule Website.RunGatePlacesTest do
  use ExUnit.Case, async: true

  alias Website.RunGate

  @limits %{
    request: %{per_key: 2, total: 3},
    socket: %{per_key: 2, total: 3},
    page: %{per_key: 2, total: 3}
  }

  defp gate(opts \\ []) do
    name = :"places#{System.unique_integer([:positive])}"
    start_supervised!({RunGate, Keyword.merge([name: name, max_open: @limits], opts)})
    name
  end

  # A process that enters, says how that went, and stays until told.
  defp enter(gate, kind, key, opts \\ []) do
    test = self()

    pid =
      spawn(fn ->
        send(test, {:entered, self(), RunGate.enter(kind, key, gate, opts)})

        receive do
          :leave ->
            RunGate.leave(kind, gate)
            send(test, {:left, self()})
            Process.sleep(:infinity)
        end
      end)

    on_exit(fn -> Process.exit(pid, :kill) end)
    assert_receive {:entered, ^pid, result}
    {pid, result}
  end

  defp leave(pid) do
    send(pid, :leave)
    assert_receive {:left, ^pid}
  end

  test "one key holds no more than its share, and others are not refused for it" do
    gate = gate()
    {first, :ok} = enter(gate, :page, :a)
    {_, :ok} = enter(gate, :page, :a)

    assert {_, {:error, :too_many}} = enter(gate, :page, :a)
    assert {_, :ok} = enter(gate, :page, :b)

    leave(first)
    assert RunGate.open(gate, :a).page == 1
  end

  test "the site holds no more than its total, and each kind is counted apart" do
    gate = gate()
    for key <- [:a, :b, :c], do: assert({_, :ok} = enter(gate, :page, key))

    assert {_, {:error, :full}} = enter(gate, :page, :d)
    assert {_, :ok} = enter(gate, :socket, :d)
    assert RunGate.open(gate) == %{page: 3, socket: 1, request: 0}
  end

  test "a place ends with its process, and nothing is remembered of the visitor" do
    gate = gate()
    {pid, :ok} = enter(gate, :socket, :a)

    Process.exit(pid, :kill)

    wait_until(fn -> RunGate.open(gate).socket == 0 end)
    assert :sys.get_state(gate).counts == %{}
    assert :sys.get_state(gate).entered == %{}
  end

  test "entering twice counts once, and leaving what was not entered counts nothing" do
    gate = gate()
    assert RunGate.enter(:request, :a, gate) == :ok
    assert RunGate.enter(:request, :a, gate) == :ok
    assert RunGate.open(gate).request == 1

    assert RunGate.leave(:request, gate) == :ok
    assert RunGate.leave(:request, gate) == :ok
    assert RunGate.open(gate).request == 0
  end

  test "a page is counted by its socket's key, whatever key it brings" do
    gate = gate()
    {socket, :ok} = enter(gate, :socket, :a)

    for key <- [:b, :c], do: assert({_, :ok} = enter(gate, :page, key, via: socket))

    assert {_, {:error, :too_many}} = enter(gate, :page, :d, via: socket)
    assert RunGate.open(gate, :a).page == 2
  end

  test "nothing new is opened while memory is over the line" do
    memory = :counters.new(1, [])
    gate = gate(open_bytes: 100, memory: fn -> :counters.get(memory, 1) end)
    assert {_, :ok} = enter(gate, :page, :a)

    :counters.put(memory, 1, 101)
    assert {_, {:error, :full}} = enter(gate, :page, :b)
  end

  defp wait_until(true?, tries \\ 500) do
    cond do
      true?.() -> :ok
      tries == 0 -> flunk("never happened")
      true -> Process.sleep(10) && wait_until(true?, tries - 1)
    end
  end
end
