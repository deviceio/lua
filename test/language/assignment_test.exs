defmodule Lua.Language.AssignmentTest do
  use ExUnit.Case, async: true

  setup do
    %{lua: Lua.new(sandboxed: [])}
  end

  test "vararg.lua early lines", %{lua: lua} do
    code = ~S"""
    function f(a, ...)
      local arg = {n = select('#', ...), ...}
      for i=1,arg.n do assert(a[i]==arg[i]) end
      return arg.n
    end
    assert(f() == 0)
    return f({1,2,3}, 1, 2, 3) == 3
    """

    assert {[true], _} = Lua.eval!(lua, code)
  end

  # Lua 5.3 §3.3.3: in a multiple assignment every value is evaluated before
  # any assignment is made.
  describe "multiple assignment evaluates all values first" do
    test "swaps two locals", %{lua: lua} do
      assert {[2, 1], _} = Lua.eval!(lua, "local a, b = 1, 2 a, b = b, a return a, b")
    end

    test "rotates three locals", %{lua: lua} do
      code = "local a, b, c = 1, 2, 3 a, b, c = c, a, b return a, b, c"
      assert {[3, 1, 2], _} = Lua.eval!(lua, code)
    end

    test "a later value reads the old value of an earlier target", %{lua: lua} do
      assert {[10, 1], _} = Lua.eval!(lua, "local a, b = 1, 2 a, b = 10, a return a, b")
    end

    test "swaps parameters", %{lua: lua} do
      code = "local function f(a, b) a, b = b, a return a, b end return f(1, 2)"
      assert {[2, 1], _} = Lua.eval!(lua, code)
    end

    test "swaps globals", %{lua: lua} do
      assert {[2, 1], _} = Lua.eval!(lua, "a, b = 1, 2 a, b = b, a return a, b")
    end

    test "swaps upvalues", %{lua: lua} do
      code = "local a, b = 1, 2 local function f() a, b = b, a end f() return a, b"
      assert {[2, 1], _} = Lua.eval!(lua, code)
    end

    test "swaps table fields", %{lua: lua} do
      code = "local t = {1, 2} t[1], t[2] = t[2], t[1] return t[1], t[2]"
      assert {[2, 1], _} = Lua.eval!(lua, code)
    end
  end

  # Lua 5.3 §3.3.3: the table and key expressions of an indexed target are
  # evaluated before any assignment is made. Expected values agree with the
  # reference interpreter; the store order of targets is undefined by the
  # manual, so no test depends on it.
  describe "multiple assignment evaluates target operands first" do
    test "the manual's example sets a[3], not a[4]", %{lua: lua} do
      code = "local a = {} local i = 3 i, a[i] = i+1, 20 return a[3], a[4], i"
      assert {[20, nil, 4], _} = Lua.eval!(lua, code)
    end

    test "a key local assigned by an earlier target", %{lua: lua} do
      code = "local t = {10, 20} local i = 1 i, t[i] = i + 1, 99 return t[1], t[2], i"
      assert {[99, 20, 2], _} = Lua.eval!(lua, code)
    end

    test "a table local assigned by an earlier target", %{lua: lua} do
      code = "local t = {} local old = t t, t.x = {}, 1 return old.x, t.x"
      assert {[1, nil], _} = Lua.eval!(lua, code)
    end

    test "a table local assigned by an earlier target, indexed target", %{lua: lua} do
      code = "local t = {} local old = t t, t[1] = {}, 5 return old[1], t[1]"
      assert {[5, nil], _} = Lua.eval!(lua, code)
    end

    test "nested index targets", %{lua: lua} do
      code = "local a = {{}, {}} local i, j = 1, 1 i, a[i][j] = 2, 5 return a[1][1], a[2][1], a[2][2]"
      assert {[5, nil, nil], _} = Lua.eval!(lua, code)
    end

    test "nested index target with a reassigned inner key", %{lua: lua} do
      code = "local a = {{}} local i, j = 1, 1 j, a[i][j] = 2, 5 return a[1][1], a[1][2]"
      assert {[5, nil], _} = Lua.eval!(lua, code)
    end

    test "nested index target whose root table is replaced", %{lua: lua} do
      code = "local a = {{}, {}} local old = a[1] local i = 1 a, a[i][1] = {{}, {}}, 7 return old[1], a[1][1]"
      assert {[7, nil], _} = Lua.eval!(lua, code)
    end

    test "an earlier index store does not change a later key read", %{lua: lua} do
      code = "local a = {1, 2} a[1], a[a[1]] = 2, 'k' return a[2]"
      assert {[2], _} = Lua.eval!(lua, code)
    end

    test "a call in the key runs once and before the stores", %{lua: lua} do
      code = """
      local a, n = {}, 0
      local function k() n = n + 1 return n end
      a[k()], a[k()] = "x", "y"
      return a[1], a[2], n
      """

      assert {["x", "y", 2], _} = Lua.eval!(lua, code)
    end

    test "a call in the key sees the state before an earlier target", %{lua: lua} do
      code = """
      local a, i = {}, 1
      local function k() return i end
      i, a[k()] = 5, "v"
      return a[1], a[5]
      """

      assert {["v", nil], _} = Lua.eval!(lua, code)
    end

    test "upvalue table prefix", %{lua: lua} do
      code = "local t = {} local old = t local function f() t, t.x = {}, 1 end f() return old.x, t.x"
      assert {[1, nil], _} = Lua.eval!(lua, code)
    end

    test "upvalue key", %{lua: lua} do
      code = "local a = {} local i = 3 local function f() i, a[i] = 4, 20 end f() return a[3], a[4]"
      assert {[20, nil], _} = Lua.eval!(lua, code)
    end

    test "global table prefix", %{lua: lua} do
      code = "G = {} local old = G G, G.x = {}, 1 return old.x, G.x"
      assert {[1, nil], _} = Lua.eval!(lua, code)
    end

    test "global key", %{lua: lua} do
      code = "gi = 3 local a = {} gi, a[gi] = 4, 20 return a[3], a[4]"
      assert {[20, nil], _} = Lua.eval!(lua, code)
    end

    test "a global key written through _G", %{lua: lua} do
      code = "gk = 'old' local a = {} _G.gk, a[gk] = 'new', 1 return a.old, a.new"
      assert {[1, nil], _} = Lua.eval!(lua, code)
    end

    test "a field replaced by an earlier target", %{lua: lua} do
      code = "local a = {b = {}} local old = a.b a.b, a.b.c = {}, 1 return old.c, a.b.c"
      assert {[1, nil], _} = Lua.eval!(lua, code)
    end

    test "a captured local key", %{lua: lua} do
      code = "local a = {} local i = 1 local f = function() return i end i, a[i] = 2, 'q' return a[1], a[2], f()"
      assert {["q", nil, 2], _} = Lua.eval!(lua, code)
    end

    test "swapping table fields still works", %{lua: lua} do
      code = "local t = {1, 2} local i, j = 1, 2 t[i], t[j] = t[j], t[i] return t[1], t[2]"
      assert {[2, 1], _} = Lua.eval!(lua, code)
    end
  end
end
