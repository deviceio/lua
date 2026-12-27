defmodule Lua.VM.GCWeakTest do
  @moduledoc """
  Weak tables as in Lua 5.3 §2.5.2: under a full collection a `__mode` table
  does not keep what only its weak slots hold.
  """
  use ExUnit.Case, async: true

  alias Lua.VM.State

  @prelude """
  local function count(t) local n = 0 for _ in pairs(t) do n = n + 1 end return n end
  local function weak(mode) return setmetatable({}, {__mode = mode}) end
  local x = 1
  """

  defp chunk(source, :compiled), do: @prelude <> source

  defp chunk(source, :interpreted) do
    {:ok, ast} = Lua.Parser.parse(@prelude <> source)
    {:ok, proto} = Lua.Compiler.compile(ast)

    strip = fn strip, proto ->
      %{proto | bytecode: nil, prototypes: Enum.map(proto.prototypes, &strip.(strip, &1))}
    end

    %Lua.Chunk{prototype: strip.(strip, proto)}
  end

  # Runs `setup`, which ends the evaluation, so that the collection which
  # follows sees no stale register; then returns what `check` returns.
  defp collected(setup, check, engine, opts \\ [gc: :auto]) do
    lua = Lua.new(opts)
    {_, lua} = Lua.eval!(lua, chunk("function count_(t) return count(t) end " <> setup, engine))
    {_, lua} = lua |> Lua.gc(mode: :major) |> Lua.eval!("return 0")
    {results, _lua} = Lua.eval!(lua, check)
    results
  end

  for engine <- [:compiled, :interpreted] do
    describe "#{engine}:" do
      @engine engine

      test "weak keys lose only the entries whose key is unreachable" do
        setup = """
        t = weak("k") kept = {}
        t[{}] = 1 t[kept] = 2 t[function() return x end] = 3 t.s = {} t[10] = {} t[true] = {} t[1.5] = {}
        """

        assert collected(setup, "return count_(t), t[kept], type(t.s), type(t[10])", @engine) == [5, 2, "table", "table"]
      end

      test "weak values lose only the entries whose value is unreachable" do
        setup = """
        t = weak("v") kept = {}
        t[1] = {} t[2] = kept t[3] = "s" t[4] = 4 t[5] = false t.f = function() return x end t[{}] = 6
        """

        assert collected(setup, "return count_(t), t[1], t[2] == kept, t.f", @engine) == [5, nil, true, nil]
      end

      test "weak keys and values lose an entry when either side is unreachable" do
        setup = """
        t = weak("kv") a, b = {}, {}
        t[a] = b t[{}] = b t[b] = {} t.s = {} t[1] = "one" t[{}] = {}
        """

        assert collected(setup, "return count_(t), t[a] == b, t[1]", @engine) == [2, true, "one"]
      end

      test "other modes leave a table strong" do
        for mode <- [~s("x"), ~s(""), "true", "1", "nil"] do
          setup = "t = setmetatable({}, {__mode = #{mode}}) t[{}] = {}"

          assert collected(setup, "return count_(t)", @engine) == [1], mode
        end
      end

      test "a function that captures nothing is removed too" do
        assert collected(~s|t = weak("v") t[1] = function() return 1 end|, "return t[1]", @engine) == [nil]
      end

      test "a value that refers to its own key does not keep it" do
        setup = """
        t = weak("k")
        for i = 1, 5 do local k = {} t[k] = {k, function() return k end} end
        """

        assert collected(setup, "return count_(t)", @engine) == [0]
      end

      test "ephemeron chains are followed from a reachable key, across tables" do
        setup = """
        a, b = weak("k"), weak("k")
        head = {}
        local k = head
        for i = 1, 20 do
          local nk = {}
          local t = i % 2 == 0 and a or b
          if i % 3 == 0 then t[k] = function() return nk end else t[k] = {nk} end
          k = i % 3 == 0 and t[k] or t[k][1]
        end
        """

        lua = "return count_(a) + count_(b)"

        assert collected(setup, lua, @engine) == [20]
        assert collected(setup <> " head = nil", lua, @engine) == [0]
      end

      test "a function key is kept while the same function is reachable" do
        setup = """
        t = weak("k")
        f = function() return x end
        t[f] = {function() return x end}
        t[t[f][1]] = "second"
        t[function() return x end] = "gone"
        """

        assert collected(setup, "return count_(t), t[t[f][1]]", @engine) == [2, "second"]
      end

      test "functions written in Elixir are never removed" do
        setup = ~S|t = weak("kv") t[1] = print t[print] = 2 t[3] = string.gmatch("a", "a")|

        assert collected(setup, "return count_(t)", @engine) == [3]
      end

      test "a userdata is removed like a table" do
        lua = Lua.set!(Lua.new(gc: :auto), [:ud], {:userdata, %{a: 1}})
        {_, lua} = Lua.eval!(lua, chunk(~S|t = weak("v") t[1] = ud t[2] = ud|, @engine))
        {[2], lua} = Lua.eval!(Lua.gc(lua, mode: :major), "return (t[1] and 1 or 0) + (t[2] and 1 or 0)")
        {_, lua} = Lua.eval!(lua, "ud = nil")

        assert {[nil, nil], _} = Lua.eval!(Lua.gc(lua, mode: :major), "return t[1], t[2]")
      end

      test "a strong reference taken before the collection keeps an entry" do
        setup = ~S|t = weak("v") t[1] = {v = 7} keep = t[1]|

        assert collected(setup, "return t[1] == keep, t[1].v", @engine) == [true, 7]
      end

      test "a weak table older than its entries, and one younger, are both cleared" do
        lua = Lua.new(gc: :auto)

        {_, lua} =
          Lua.eval!(lua, chunk(~S|old = setmetatable({}, {__mode = "v"}) kept = {} young_of = {{}}|, @engine))

        lua = Lua.gc(lua, mode: :major)

        {_, lua} =
          Lua.eval!(
            lua,
            chunk(
              ~S|old[1] = {} old[2] = kept
          new = setmetatable({}, {__mode = "v"}) new[1] = young_of[1] new[2] = {} young_of = nil|,
              @engine
            )
          )

        lua = Lua.gc(lua, mode: :major)

        assert {[nil, true, nil, nil], _} = Lua.eval!(lua, "return old[1], old[2] == kept, new[1], new[2]")
      end

      test "a minor collection leaves weak tables alone" do
        {_, lua} = Lua.eval!(Lua.new(gc: :auto), chunk(~S|t = weak("v") t[1] = {v = 1}|, @engine))
        lua = Lua.gc(lua, mode: :minor)

        assert {[1], lua} = Lua.eval!(lua, "return t[1].v")
        assert {[nil], _} = Lua.eval!(Lua.gc(lua, mode: :major), "return t[1]")
      end

      test "__mode set after the metatable is honoured" do
        setup = ~S|mt = {} t = setmetatable({}, mt) t[1] = {} mt.__mode = "v"|

        assert collected(setup, "return t[1]", @engine) == [nil]
      end

      test "with collection off __mode does nothing" do
        {_, lua} = Lua.eval!(chunk(~S|t = weak("kv") t[{}] = {} collectgarbage()|, @engine))

        assert {[true], _} = Lua.eval!(lua, "return next(t) ~= nil")
      end

      test "# of a weak array stops at the first removed entry" do
        source = """
        local t, hold = weak("v"), {}
        for i = 1, 10 do t[i] = {} end
        for i = 1, 5 do hold[i] = t[i] end
        collectgarbage()
        return #t, count(t)
        """

        assert {[5, 5], _} = Lua.eval!(Lua.new(gc: :auto), chunk(source, @engine))
      end

      test "next goes on after the entry it stands on is removed" do
        source = """
        local t, hold = weak("v"), {}
        for i = 1, 20 do local v = {} t["k" .. i] = v if i % 2 == 0 then hold[i] = v end end
        local seen = {}
        local k = next(t)
        while k do
          seen[k] = true
          collectgarbage()
          k = next(t, k)
        end
        local n = 0
        for i = 2, 20, 2 do if seen["k" .. i] then n = n + 1 end end
        return n, count(t) < 13
        """

        assert {[10, true], _} = Lua.eval!(Lua.new(gc: :auto), chunk(source, @engine))
      end

      test "a collection during a run clears what the running loop made" do
        source = """
        local t = weak("kv")
        for i = 1, 2000 do t[{}] = {} t[i .. ""] = {} end
        return count(t)
        """

        assert {[n], _lua} = Lua.eval!(Lua.new(gc: :auto), chunk(source, @engine))
        assert n < 2000
      end

      test "a function a waiting frame holds is not removed by a loop run inside" do
        source = """
        local t = weak("kv")
        local function outer()
          local f = function() return x end
          t[1] = f t[f] = "key"
          pcall(function() collectgarbage() end)
          table.sort({3, 2, 1}, function(a, b) collectgarbage() return a < b end)
          return t[1] == f, t[f]
        end
        return outer()
        """

        assert {[true, "key"], _} = Lua.eval!(Lua.new(gc: :auto), chunk(source, @engine))
      end

      test "a cache of weak keys does not pile up removed keys" do
        source = ~S|t = weak("k") for i = 1, 100 do t[{}] = i end|
        {_, lua} = Lua.eval!(Lua.new(gc: :auto), chunk(source, @engine))
        lua = Lua.gc(lua, mode: :major)
        {[%{id: id}], lua} = Lua.eval!(lua, "return t", decode: false)
        table = State.get_table(lua.state, {:tref, id})

        assert table.data == %{}
        assert table.order == [] and table.order_tail == [] and table.dead == %{}
      end
    end
  end
end
