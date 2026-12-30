defmodule Website.RunGatePlacesTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Website.RunGate

  @limits %{
    request: %{per_key: 2, total: 3},
    socket: %{total: 3},
    page: %{total: 3}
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

        obey(test, kind, gate)
      end)

    on_exit(fn -> Process.exit(pid, :kill) end)
    assert_receive {:entered, ^pid, result}
    {pid, result}
  end

  defp obey(test, kind, gate) do
    receive do
      :leave ->
        RunGate.leave(kind, gate)
        send(test, {:left, self()})

      :touch ->
        RunGate.touch(gate)
        send(test, {:touched, self()})

      message ->
        send(test, {:told, self(), message})
    end

    obey(test, kind, gate)
  end

  defp touch(pid) do
    send(pid, :touch)
    assert_receive {:touched, ^pid}
  end

  # Room for four pages, and no limit of one visitor's in the way.
  defp small(opts) do
    limit = %{total: 4}
    gate([max_open: %{request: limit, socket: limit, page: limit}, protected: 1] ++ opts)
  end

  defp leave(pid) do
    send(pid, :leave)
    assert_receive {:left, ^pid}
  end

  test "one key has no more than its share of requests, and others are not refused for it" do
    gate = gate()
    {first, :ok} = enter(gate, :request, :a)
    {_, :ok} = enter(gate, :request, :a)

    assert {_, {:error, :too_many}} = enter(gate, :request, :a)
    assert {_, :ok} = enter(gate, :request, :b)

    leave(first)
    assert RunGate.open(gate, :a).request == 1
  end

  test "one key's share does not apply until the machine is under pressure" do
    limit = %{per_key: 2, total: 10}
    gate = gate(max_open: %{request: limit, socket: limit, page: limit})

    for _ <- 1..5, do: assert({_, :ok} = enter(gate, :request, :a))
    assert {_, {:error, :too_many}} = enter(gate, :request, :a)
    assert {_, :ok} = enter(gate, :socket, :a)
  end

  test "memory over half of the line is pressure" do
    limit = %{per_key: 1, total: 100}
    memory = :counters.new(1, [])

    gate =
      gate(
        max_open: %{request: limit, socket: limit, page: limit},
        open_bytes: 100,
        memory: fn -> :counters.get(memory, 1) end
      )

    for _ <- 1..3, do: assert({_, :ok} = enter(gate, :request, :a))

    :counters.put(memory, 1, 51)
    assert {_, {:error, :too_many}} = enter(gate, :request, :a)
  end

  test "one visitor's many idle pages and sockets refuse nobody a page or a socket" do
    memory = fn -> 60 end
    limit = %{total: 200}

    gate =
      gate(
        max_open: %{request: limit, socket: limit, page: limit},
        open_bytes: 100,
        memory: memory
      )

    for kind <- [:page, :socket], key <- [:idler, :office], _ <- 1..75 do
      assert {_, :ok} = enter(gate, kind, key)
    end
  end

  test "a visitor with no known address has no share of their own, and it is said once" do
    gate = gate()

    log =
      capture_log(fn ->
        assert {_, :ok} = enter(gate, :page, nil)
        assert {_, :ok} = enter(gate, :page, nil)
        assert {_, :ok} = enter(gate, :page, nil)
        assert {_, {:error, :full}} = enter(gate, :page, nil)
      end)

    assert [_, _] = String.split(log, "address is not known")
  end

  test "a full site closes the longest unused page of the visitor holding the most" do
    gate = small([])
    {first, :ok} = enter(gate, :page, :a)
    {second, :ok} = enter(gate, :page, :a)
    {_, :ok} = enter(gate, :page, :a)
    {_, :ok} = enter(gate, :page, :b)
    Process.sleep(2)
    touch(first)

    assert {_, :ok} = enter(gate, :page, :c)

    assert_receive {:told, ^second, {RunGate, :evicted}}
    assert RunGate.open(gate, :a).page == 2
    assert RunGate.open(gate).page == 4
  end

  test "pages in use by visitors holding as much as the newcomer are left alone" do
    gate = small([])
    for key <- [:a, :b, :c, :d], do: assert({_, :ok} = enter(gate, :page, key))

    assert {_, {:error, :full}} = enter(gate, :page, :e)
    refute_receive {:told, _, _}, 50
  end

  test "a page unused for long enough gives way to anyone" do
    gate = small(idle_ms: 1_000)
    [oldest | rest] = for key <- [:a, :b, :c, :d], do: elem(enter(gate, :page, key), 0)
    Process.sleep(1_100)
    Enum.each(rest, &touch/1)

    assert {_, :ok} = enter(gate, :page, :e)
    assert_receive {:told, ^oldest, {RunGate, :evicted}}
    assert {_, {:error, :full}} = enter(gate, :page, :f)
  end

  test "the gate runs ahead of the pages it counts" do
    gate = gate()

    assert Process.info(Process.whereis(gate), :priority) == {:priority, :high}
  end

  test "a block's use of its pages keeps only so many of them open" do
    limit = %{total: 4}
    gate = gate(max_open: %{request: limit, socket: limit, page: limit}, protected: 2)
    [first | rest] = for _ <- 1..4, do: elem(enter(gate, :page, :a), 0)
    Process.sleep(2)
    Enum.each(rest, &touch/1)

    # All used a moment ago, but only two of them are kept for it.
    assert {_, :ok} = enter(gate, :page, :b)
    assert_receive {:told, ^first, {RunGate, :evicted}}
    assert {_, :ok} = enter(gate, :page, :b)
    assert {_, {:error, :full}} = enter(gate, :page, :c)
    assert RunGate.open(gate, :a).page == 2
  end

  test "a page in use is not closed for a newcomer, however much its block holds" do
    limit = %{total: 4}
    gate = gate(max_open: %{request: limit, socket: limit, page: limit}, protected: 4)
    for _ <- 1..4, do: enter(gate, :page, :a)

    assert {_, {:error, :full}} = enter(gate, :page, :b)
    refute_receive {:told, _, _}, 50
  end

  test "addresses of one block are ranked together" do
    gate = small([])
    {_, :ok} = enter(gate, :page, :a, group: :block)
    {_, :ok} = enter(gate, :page, :b, group: :block)
    {_, :ok} = enter(gate, :page, :c, group: :block)
    {_, :ok} = enter(gate, :page, :office)

    assert {_, :ok} = enter(gate, :page, :d)
    assert_receive {:told, _, {RunGate, :evicted}}
    assert RunGate.open(gate, :office).page == 1
  end

  test "there is room for a closed page to come back only with places to spare" do
    limit = %{total: 20}
    gate = gate(max_open: %{request: limit, socket: limit, page: limit})
    pages = for _ <- 1..18, do: elem(enter(gate, :page, :a), 0)
    assert RunGate.room?(gate)

    {last, :ok} = enter(gate, :page, :a)
    refute RunGate.room?(gate)

    leave(last)
    leave(hd(pages))
    assert RunGate.room?(gate)

    :sys.suspend(gate)
    refute RunGate.room?(gate)
  end

  test "pages asking to come back are not all sent to the same spare places" do
    limit = %{total: 20}
    memory = fn -> flunk("the memory was read") end

    gate =
      gate(
        max_open: %{request: limit, socket: limit, page: limit},
        return_ms: 500,
        memory: memory
      )

    assert RunGate.room?(gate)
    :sys.replace_state(gate, &%{&1 | returning: [], memory: fn -> 0 end})
    for _ <- 1..17, do: enter(gate, :page, :a)
    :sys.replace_state(gate, &%{&1 | memory: memory})

    assert RunGate.room?(gate)
    assert RunGate.room?(gate)
    refute RunGate.room?(gate)

    Process.sleep(600)
    assert RunGate.room?(gate)
  end

  test "a gate that does not answer holds nobody up" do
    gate = gate()
    :sys.suspend(gate)

    log =
      capture_log(fn ->
        assert RunGate.enter(:page, :a, gate, timeout: 20) == :ok
        assert RunGate.leave(:page, gate) == :ok
      end)

    assert log =~ "did not answer"

    :sys.resume(gate)
    assert RunGate.open(gate).page == 0
  end

  # A gate that takes `ms` of work over each answer.
  defp slow_gate(ms) do
    gate(open_bytes: 100, memory: fn -> spin(System.monotonic_time(:millisecond) + ms) end)
  end

  defp spin(until),
    do: if(System.monotonic_time(:millisecond) < until, do: spin(until), else: 0)

  test "turning away a request of a full site does not read the memory" do
    test = self()

    memory = fn ->
      send(test, :read)
      0
    end

    max_open = %{request: %{per_key: 5, total: 1}}
    gate = gate(open_bytes: 100, memory: memory, max_open: max_open)

    assert RunGate.enter(:request, :a, gate) == :ok
    assert_receive :read
    other = Task.async(fn -> RunGate.enter(:request, :b, gate) end)
    assert Task.await(other) == {:error, :full}
    refute_receive :read
  end

  test "a gate that is busy is waited for, so that the newcomer is still counted" do
    gate = slow_gate(250)

    assert RunGate.enter(:page, :a, gate, timeout: 100) == :ok
    assert RunGate.open(gate).page == 1
  end

  test "a gate that stays busy turns newcomers away rather than let them by" do
    gate = slow_gate(1_500)

    assert RunGate.enter(:page, :a, gate, timeout: 100) == {:error, :full}
    assert RunGate.open(gate).page == 0
    refute_receive _, 0
  end

  test "an admission nobody waits for any more takes no place and closes no page" do
    gate = gate(max_open: %{page: %{per_key: 5, total: 1}}, idle_ms: 0)
    test = self()

    held =
      spawn(fn ->
        :ok = RunGate.enter(:page, :a, gate)
        send(test, :held)
        receive do: (message -> send(test, {:held_got, message}))
      end)

    assert_receive :held
    :sys.suspend(gate)

    # A stopped gate lets the newcomer in uncounted, and does nothing for it
    # later.
    assert RunGate.enter(:page, :b, gate, timeout: 20) == :ok
    Process.sleep(250)
    :sys.resume(gate)

    assert RunGate.open(gate, :a).page == 1
    assert RunGate.open(gate, :b).page == 0
    refute_receive {:held_got, _}, 50
    Process.exit(held, :kill)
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

    assert RunGate.open(gate, :a).page == 2
    assert RunGate.open(gate, :b).page == 0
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
