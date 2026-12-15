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
end
