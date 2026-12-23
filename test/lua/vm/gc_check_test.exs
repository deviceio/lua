defmodule Lua.VM.GCCheckTest do
  @moduledoc "The collector's test oracle has to fail when the heap is wrong."
  use ExUnit.Case, async: true

  alias Lua.GCCheck
  alias Lua.VM.State

  defp state do
    {_, lua} = Lua.eval!(Lua.new(), "local n = 1 t = {inner = {}} function f() return n end")
    Lua.gc(lua, mode: :major).state
  end

  defp table_id(state, name) do
    {:tref, id} = State.get_global(state, name)
    id
  end

  test "accepts a collected heap" do
    state = state()
    assert GCCheck.invariant!(state) == :ok
  end

  test "rejects a freed table that is still referenced" do
    state = state()
    broken = %{state | tables: Map.delete(state.tables, table_id(state, "t"))}

    assert_raise RuntimeError, ~r/freed object/, fn -> GCCheck.invariant!(broken) end
    assert_raise RuntimeError, ~r/freed or changed/, fn -> GCCheck.collected!(state, broken, [], :major) end
  end

  test "rejects a freed closure variable" do
    state = state()
    {:compiled_closure, _, {cell}} = State.get_global(state, "f")

    assert_raise RuntimeError, ~r/freed object/, fn ->
      GCCheck.invariant!(%{state | upvalue_cells: Map.delete(state.upvalue_cells, cell)})
    end
  end

  test "rejects an old table that points at a young one without being remembered" do
    {_, lua} = Lua.eval!(%{Lua.new() | state: state()}, "t = {} function g() end")
    state = Lua.gc(lua, mode: :major).state
    {_, lua} = Lua.eval!(%{lua | state: state}, "t.young = {}")

    assert_raise RuntimeError, ~r/not remembered/, fn ->
      GCCheck.invariant!(%{lua.state | gc: %{lua.state.gc | remembered: %{}}})
    end
  end

  test "rejects a major collection that kept garbage" do
    {_, lua} = Lua.eval!(Lua.new(), "local _ = {}")

    assert_raise RuntimeError, ~r/unreachable/, fn ->
      GCCheck.collected!(lua.state, lua.state, [], :major)
    end
  end
end
