defmodule Lua.VM.GCAutoTest do
  @moduledoc """
  Pins `Lua.new(gc: :auto)`: which calls collect, what survives, and that a
  state left at the default is never collected behind the host's back.
  """
  use ExUnit.Case, async: true

  alias Lua.GCEvents
  alias Lua.VM.GCAutoTest

  @garbage "for i = 1, 50 do local t = {{i}} end"

  # Every call collects, and a major follows as soon as anything survives it.
  defp eager(opts \\ []), do: Lua.new([gc: :auto, gc_minor_after: 1, gc_major_pause: 100] ++ opts)

  defp tables(lua), do: map_size(lua.state.tables)

  defp eval(lua, code, opts \\ []) do
    {_results, lua} = Lua.eval!(lua, code, opts)
    lua
  end

  # Grows the live heap, so that the collection ending this call is a major.
  defp major(lua), do: eval(lua, "grown = grown or {} for i = 1, 20 do grown[#grown + 1] = {} end")

  defp freed?(lua, ref) do
    Lua.decode!(lua, ref)
    false
  rescue
    Lua.RuntimeException -> true
  end

  # A collection made while a script runs keeps everything from before the run,
  # so it must not stand in for one that does not.
  describe "garbage from earlier evaluations" do
    test "is freed although each run collects while it runs" do
      lua = eager()
      lua = Enum.reduce(1..50, lua, fn _, lua -> eval(lua, "for i = 1, 3000 do local x = {} end") end)

      assert tables(lua) < 10_000
    end
  end

  describe "options" do
    test "the default is manual, and nothing is ever collected" do
      lua = Lua.new()

      {lua, events} =
        GCEvents.capture(fn ->
          lua = lua |> eval(@garbage) |> eval(@garbage)
          {:ok, _, lua} = Lua.call_function(lua, [:type], [1])
          {_, lua} = Lua.call_function!(lua, [:type], [1])
          lua
        end)

      assert events == []
      assert tables(lua) == tables(Lua.new()) + 200
      assert lua.state.gc.major_at == 0
    end

    test "gc: :manual is the default spelled out" do
      assert Lua.new(gc: :manual).state.gc == Lua.new().state.gc
    end

    test "rejects other values" do
      for {option, value} <- [
            gc: true,
            gc: :on,
            gc_minor_after: 0,
            gc_minor_after: 1.5,
            gc_major_pause: 99,
            gc_major_pause: :infinity
          ] do
        assert_raise ArgumentError, ~r/:#{option} must be/, fn -> Lua.new([{option, value}]) end
      end
    end

    test "the thresholds also pace Lua.gc/2" do
      lua = [gc_minor_after: 10] |> Lua.new() |> Lua.gc(mode: :major)
      lua = eval(lua, "for i = 1, 20 do local t = {i} end")

      assert tables(Lua.gc(lua)) < tables(lua)

      lua = [gc_minor_after: 1_000_000] |> Lua.new() |> Lua.gc(mode: :major)
      lua = eval(lua, "for i = 1, 20 do local t = {i} end")

      assert Lua.gc(lua) == lua
    end

    test "gc_minor_after holds collections back" do
      lua = eval(Lua.new(gc: :auto, gc_minor_after: 1_000_000), "x = 1")

      {_, events} = GCEvents.capture(fn -> lua |> eval(@garbage) |> eval(@garbage) end)

      assert events == []
    end

    test "gc_major_pause decides when the whole heap is traced again" do
      options = [gc: :auto, gc_minor_after: 1, gc_major_pause: 1_000]
      heap = fn lua -> tables(lua) + map_size(lua.state.upvalue_cells) + map_size(lua.state.userdata) end

      fresh = Lua.new(options)
      assert fresh.state.gc.major_at == 10 * heap.(fresh)

      traced = fresh |> eval("kept = {{}, {}}") |> Lua.gc(mode: :major)
      assert traced.state.gc.major_at == 10 * heap.(traced)
    end

    test "a new state does not trace the standard library after its first small call" do
      {_, events} = GCEvents.capture(fn -> eval(Lua.new(gc: :auto), "x = {}") end)

      assert events == []
    end
  end

  describe "when it runs" do
    test "after eval!/3 on a string and on a chunk" do
      lua = eager()
      {chunk, lua} = Lua.load_chunk!(lua, @garbage)
      before = tables(eval(lua, "x = 1"))

      assert tables(eval(lua, @garbage)) == before
      assert tables(eval(lua, chunk)) == before
    end

    test "after call_function/3 and call_function!/3" do
      lua = eval(eager(), "function churn() #{@garbage} end")
      before = tables(lua)
      # No collection while the function runs, so what goes is what the entry
      # point's own collection took.
      lua = %{lua | state: %{lua.state | gc_at: %Lua.VM.State{}.gc_at}}

      assert {:ok, [], after_call} = Lua.call_function(lua, :churn, [])
      assert tables(after_call) == before

      assert {[], after_bang} = Lua.call_function!(lua, :churn, [])
      assert tables(after_bang) == before
    end

    test "inside a callback it keeps what the outer script holds, through nested calls" do
      parent = self()

      lua =
        Lua.set!(eager(), [:nested], fn [], lua ->
          {_, lua} = Lua.eval!(lua, "function made() #{@garbage} return 1 end")
          {:ok, [1], lua} = Lua.call_function(lua, :made, [])
          {[1], lua} = Lua.call_function!(lua, :made, [])
          send(parent, {:inside, lua})
          {[], lua}
        end)

      {{[50], _lua}, events} =
        GCEvents.capture(fn ->
          Lua.eval!(lua, """
          local held = {}
          for i = 1, 50 do held[i] = {i} end
          nested()
          return held[50][1]
          """)
        end)

      assert_received {:inside, inside}
      assert tables(inside) >= tables(lua) + 51
      assert Enum.all?(events, fn {_, _, metadata} -> metadata.trigger == :automatic end)
    end

    @tag :tmp_dir
    test "a collection inside require keeps what the outer script holds", %{tmp_dir: dir} do
      File.write!(Path.join(dir, "churn.lua"), "#{@garbage} return { made = true }")

      # a major pause this long leaves only minor collections
      lua = Lua.new(sandboxed: [], gc: :auto, gc_minor_after: 1, gc_major_pause: 100_000)
      lua = Lua.set_lua_paths(lua, Path.join(dir, "?.lua"))

      {{results, lua}, events} =
        GCEvents.capture(fn ->
          Lua.eval!(lua, """
          local held = { {1}, {2} }
          local churn = require("churn")
          return held[2][1], churn.made
          """)
        end)

      assert results == [2, true]
      assert Enum.all?(events, fn {_, _, metadata} -> metadata.trigger == :automatic end)
      assert tables(eval(lua, "x = 1")) <= tables(lua)
    end

    test "after code a module runs when it is installed" do
      lua = Lua.load_api(eager(), GCAutoTest.Installs)

      assert {[2], _} = Lua.eval!(lua, "return installed[2]")
    end
  end

  describe "what the call returns" do
    test "a table returned with decode: false survives, with everything under it" do
      {[table], lua} = Lua.eval!(eager(), "return { inner = { 1, 2 } }", decode: false)

      assert [{"inner", [{1, 1}, {2, 2}]}] = Lua.decode!(lua, table)
    end

    test "a compiled chunk's returned table survives too" do
      {chunk, lua} = Lua.load_chunk!(eager(), "return { 1, 2 }")
      {[table], lua} = Lua.eval!(lua, chunk, decode: false)

      assert Lua.decode!(lua, table) == [{1, 1}, {2, 2}]
    end

    test "a function returned with decode: false keeps its upvalues, call after call" do
      # Each call grows the live heap, so each ends in a major collection.
      {[function], lua} =
        Lua.eval!(eager(), "local n = {} return function() n[#n + 1] = {} return #n end", decode: false)

      assert {:ok, [1], lua} = Lua.call_function(lua, function, [])
      assert {:ok, [2], lua} = Lua.call_function(lua, function, [])
      assert {[3], _} = Lua.call_function!(lua, function, [])
    end

    test "a function inside a decoded result can be called" do
      {[[{"f", function}]], lua} = Lua.eval!(eager(), "local n = {7} return { f = function() return n[1] end }")

      assert {:ok, [7], _} = Lua.call_function(lua, function, [])
    end

    test "userdata survives" do
      lua = eager()
      {ref, lua} = Lua.encode!(lua, {:userdata, :payload})
      lua = Lua.set!(lua, [:data], ref)

      {[returned], lua} = Lua.eval!(lua, "local d = data data = nil return d", decode: false)

      assert Lua.decode!(lua, returned) == {:userdata, :payload}
    end

    test "call_function returns survive" do
      lua = eval(eager(), "function make() return {3} end")

      assert {:ok, [table], lua} = Lua.call_function(lua, :make, [])
      assert Lua.decode!(lua, table) == [{1, 3}]

      assert {[table], lua} = Lua.call_function!(lua, :make, [])
      assert Lua.decode!(lua, table) == [{1, 3}]
    end

    test "the arguments the host passed survive that call" do
      lua = eval(eager(), "function fill(t) t[1] = {9} end")
      {table, lua} = Lua.encode!(lua, %{})

      assert {:ok, [], lua} = Lua.call_function(lua, :fill, [table])
      assert Lua.decode!(lua, table) == [{1, [{1, 9}]}]

      assert {[], lua} = Lua.call_function!(lua, :fill, [table])
      assert Lua.decode!(lua, table) == [{1, [{1, 9}]}]
    end
  end

  describe "what only the host holds" do
    test "is freed by a later call, and using it raises" do
      {[table], lua} = Lua.eval!(eager(), "return {1}", decode: false)
      lua = major(lua)

      assert freed?(lua, table)
      assert_raise Lua.RuntimeException, ~r/not in this Lua state/, fn -> Lua.decode!(lua, table) end
    end

    test "survives in a global or private storage" do
      {[table], lua} = Lua.eval!(eager(), "kept = {1} return kept", decode: false)

      refute freed?(major(lua), table)

      {[table], lua} = Lua.eval!(eager(), "return {1}", decode: false)
      lua = Lua.put_private(lua, :kept, table)

      refute freed?(major(lua), table)
    end
  end

  describe "errors" do
    test "call_function/3 collects the unwound state and keeps the error value" do
      lua = eval(eager(), "function fail() #{@garbage} error({ code = 7 }) end")
      before = tables(lua)

      assert {:error, exception, lua} = Lua.call_function(lua, :fail, [])
      assert Lua.decode!(lua, exception.value) == [{"code", 7}]
      assert tables(lua) <= before + 3
      assert lua.state.running == false
      assert {[1], _} = Lua.eval!(lua, "return 1")
    end

    test "a failed name lookup still returns a usable state" do
      assert {:error, _, lua} = Lua.call_function(eager(), [:missing], [])
      assert {[1], _} = Lua.eval!(lua, "return 1")
    end

    test "the instruction and depth budgets still end an evaluation, and reset after it" do
      lua = eager(max_instructions: 1_000, max_call_depth: 20)
      lua = eval(lua, "function spin() while true do local t = {} end end function deep() return (deep()) end")

      for name <- [:spin, :deep] do
        assert {:error, _, lua} = Lua.call_function(lua, name, [])
        assert lua.state.call_depth == 0
        assert lua.state.running == false
        assert {[2], _} = Lua.eval!(lua, "local t = {1, 2} return #t")
      end
    end

    test "the raising variants leave the caller's state as it was" do
      lua = eval(eager(), "keep = {5} function fail() keep = nil #{@garbage} error('no') end")

      assert_raise Lua.RuntimeException, fn -> Lua.eval!(lua, "fail()") end
      assert_raise Lua.RuntimeException, fn -> Lua.call_function!(lua, :fail, []) end
      assert {[5], _} = Lua.eval!(lua, "return keep[1]")
    end
  end

  describe "states the host keeps" do
    test "one captured inside a callback keeps everything it held" do
      parent = self()

      lua =
        Lua.set!(eager(), [:capture], fn [], lua ->
          send(parent, {:captured, lua})
          {[], lua}
        end)

      eval(lua, "local held = {} capture()")
      assert_received {:captured, captured}

      later = captured |> eval(@garbage) |> eval(@garbage)

      assert Map.keys(captured.state.tables) -- Map.keys(later.state.tables) == []
    end

    test "an older copy still holds what it held" do
      older = eval(eager(), "x = {1}")
      newer = eval(older, "x = nil #{@garbage}")

      assert {[1], _} = Lua.eval!(older, "return x[1]")
      assert {[nil], _} = Lua.eval!(newer, "return x")
    end

    test "a callback that rolls the state back leaves a heap that collects cleanly" do
      earlier = eval(eager(), "shared = { {1} }")

      lua = earlier
      lua = Lua.set!(lua, [:rollback], fn [], _lua -> {[], earlier} end)

      {_, lua} = Lua.eval!(lua, "local t = {} shared[2] = {2} rollback() extra = {3}")

      assert {[1, 3], lua} = Lua.eval!(major(lua), "return shared[1][1], extra[1]")
      assert lua.state.running == false
    end
  end

  defmodule Installs do
    @moduledoc false
    use Lua.API, scope: "installs"

    @impl Lua.API
    def install(_lua, _scope, _data), do: "installed = { {}, 2 }"
  end
end
