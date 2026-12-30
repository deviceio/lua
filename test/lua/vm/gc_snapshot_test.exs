defmodule Lua.VM.GCSnapshotTest do
  use ExUnit.Case, async: true

  alias Lua.GCCheck
  alias Lua.VM.GC

  setup do
    lua = Lua.new()
    %{lua: lua, base: lua.state.next_id}
  end

  defp run(lua, source) do
    {_values, lua} = Lua.eval!(lua, source)
    lua
  end

  defp snap(lua, base, opts \\ []), do: GC.snapshot(lua.state, Keyword.put(opts, :hide_below, base))

  test "a new state shows nothing", %{lua: lua, base: base} do
    assert %{totals: %{young: 0, old: 0, dead_young: 0, dead_old: 0}, nodes: [], roots: [], truncated?: false} =
             snap(lua, base)
  end

  test "marks generations and reachability before and after each mode", %{lua: lua, base: base} do
    lua = run(lua, "kept = { {} }  drop = {}  drop = nil")
    assert %{totals: %{young: 2, old: 0, dead_young: 1, dead_old: 0}} = snap(lua, base)

    lua = Lua.gc(lua, mode: :minor)
    assert %{totals: %{young: 0, old: 2, dead_young: 0, dead_old: 0}} = snap(lua, base)

    lua = run(lua, "kept[1] = { n = 1 }")
    after_write = snap(lua, base)
    assert %{totals: %{young: 1, old: 1, dead_old: 1, remembered: 1}} = after_write
    assert [%{remembered?: true, generation: :old}] = Enum.filter(after_write.nodes, & &1.remembered?)
    assert Enum.any?(after_write.edges, &(&1.key == 1))

    assert %{totals: %{young: 0, old: 2, dead_old: 0}} = snap(Lua.gc(lua, mode: :major), base)
  end

  test "reachability agrees with the test oracle", %{lua: lua, base: base} do
    lua =
      run(lua, """
      local held = { {} }
      get = function() return held end
      a = {} a.b = { a = a }
      setmetatable(a, { __index = { z = {} } })
      do local x = {} x.y = {} end
      """)

    {live, _} = GCCheck.reachable(lua.state)

    expected =
      for {tag, id} <- live, (tag == :t and id >= base) or tag == :c, into: MapSet.new() do
        {if(tag == :t, do: :table, else: :cell), id}
      end

    actual = for node <- snap(lua, base).nodes, node.reachable?, into: MapSet.new(), do: node.id
    assert actual == expected
  end

  test "lists what each global and the kept values hold", %{lua: lua, base: base} do
    lua = run(lua, "one = {} two = { {}, {} } n = 3")
    {[ref], lua} = Lua.eval!(lua, "return { {} }", decode: false)

    assert [%{name: :keep, objects: 2}, %{name: {:global, "one"}, objects: 1}, %{name: {:global, "two"}, objects: 3}] =
             snap(lua, base, keep: [ref]).roots
  end

  test "stops tracing roots one by one past a limit", %{lua: lua, base: base} do
    lua = run(lua, "for i = 1, 20 do _G['g' .. i] = {} end")
    assert %{name: {:more, 8}} = List.last(snap(lua, base).roots)
  end

  test "returns totals only above max_nodes", %{lua: lua, base: base} do
    lua = run(lua, "t = {} for i = 1, 10 do t[i] = {} end")

    assert %{truncated?: true, nodes: [], edges: [], totals: %{young: 11}, roots: [%{objects: 11}]} =
             snap(lua, base, max_nodes: 5)
  end

  test "changes nothing", %{lua: lua, base: base} do
    lua = run(lua, "a = {} b = {} b = nil")
    before = lua.state
    snap(lua, base)
    assert lua.state == before
  end

  test "draws one edge for each pair of objects", %{lua: lua, base: base} do
    lua = run(lua, "a = {} b = {} for i = 1, 1000 do a[i] = b end")

    assert %{edges: [%{key: 1}], omitted_edges: 0} = snap(lua, base)
  end

  test "stops at max_edges and says how many are left out", %{lua: lua, base: base} do
    lua = run(lua, "a = {} b = {} c = {} a[1] = b a[2] = c b[1] = c")

    assert %{edges: [_], omitted_edges: 2} = snap(lua, base, max_edges: 1)
  end

  test "follows table keys as well as values", %{lua: lua, base: base} do
    lua = run(lua, "local key = {} holder = { [key] = true }")

    assert %{edges: [%{from: {:table, from}, to: {:table, to}}]} = snap(lua, base)
    assert from != to
  end

  test "a library table is a root once a script hangs something on it", %{lua: lua, base: base} do
    {_, lua} = Lua.eval!(lua, "math.saved = {}")

    assert [%{name: {:global, "math"}, objects: 1}] = snap(lua, base).roots
  end

  test "a root's count includes what it reaches through a hidden table" do
    lua = Lua.new()
    base = lua.state.next_id
    {_, lua} = Lua.eval!(lua, "a = {lib = math} math.saved = {}")

    assert [%{name: {:global, "a"}, objects: 2}, %{name: {:global, "math"}, objects: 1}] = snap(lua, base).roots
  end

  test "a local that a closure captured is reachable while its function waits on a host function", %{base: base} do
    test = self()

    lua =
      Lua.set!(Lua.new(), [:look], fn _args, lua ->
        send(test, {:snapshot, snap(lua, base)})
        {[], lua}
      end)

    # Nothing but the running script's own frame holds the captured variable.
    Lua.eval!(lua, """
    local captured = {}
    local get = function() return captured end
    look()
    return get()
    """)

    assert_received {:snapshot, %{nodes: nodes, totals: %{dead_young: 0}}}
    assert [%{reachable?: true}] = Enum.filter(nodes, &match?({:cell, _}, &1.id))
  end

  test "a returned function still points at what it holds" do
    {[fun], lua} = Lua.eval!(Lua.new(), "local t = {} return function() return t end")
    base = Lua.new().state.next_id

    assert [%{name: :keep, refs: [_ | _]}] = GC.snapshot(lua.state, hide_below: base, keep: [fun]).roots
  end

  test "the globals table is not counted when nothing is hidden" do
    {_, lua} = Lua.eval!(Lua.new(), "a = {}")
    roots = GC.snapshot(lua.state).roots

    assert %{objects: 1} = Enum.find(roots, &(&1.name == {:global, "a"}))
  end

  test "a kept value's preview does not keep what the value no longer reaches" do
    lua = Lua.new() |> Lua.eval!("c = {}") |> elem(1) |> Lua.gc(mode: :major)
    {[wrapped], lua} = Lua.eval!(lua, "local old = c c = nil return { old }", decode: false)
    lua = Lua.gc(lua, mode: :minor)
    base = Lua.new().state.next_id

    snapshot = GC.snapshot(lua.state, hide_below: base, keep: [wrapped])

    refute Enum.any?(snapshot.nodes, & &1.reachable?)
  end
end
