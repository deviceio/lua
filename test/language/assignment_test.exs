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

  # A closure created in a later target's operand can capture a local an
  # earlier target assigns. The write must reach the closure's cell, on the
  # compiled path and on the interpreter fallback (a function that reads a
  # global through `_G` is not compiled).
  describe "a closure in a target operand captures an assigned local" do
    for {path, prefix} <- [compiled: "", interpreted: "local _fb = _G and _G "] do
      @prefix prefix

      test "closure in the key (#{path})", %{lua: lua} do
        code =
          "return (function() #{@prefix}local i = 1 local t = {} i, t[function() return i end] = 5, 1 return i end)()"

        assert {[5], _} = Lua.eval!(lua, code)
      end

      test "the closure sees the write (#{path})", %{lua: lua} do
        code = """
        return (function()
          #{@prefix}
          local i, f = 1, nil
          local t = {}
          local function key(g) f = g return "k" end
          i, t[key(function() return i end)] = 5, 1
          return i, f(), t.k
        end)()
        """

        assert {[5, 5, 1], _} = Lua.eval!(lua, code)
      end

      test "closure in the table prefix expression (#{path})", %{lua: lua} do
        code = """
        return (function()
          #{@prefix}
          local i, f = 1, nil
          local t = {}
          local function reg(g) f = g return t end
          i, reg(function() return i end).x = 5, 1
          return i, f(), t.x
        end)()
        """

        assert {[5, 5, 1], _} = Lua.eval!(lua, code)
      end

      test "closure in a nested index (#{path})", %{lua: lua} do
        code = """
        return (function()
          #{@prefix}
          local k, f = 1, nil
          local function reg(g) f = g return 1 end
          local a = {{}}
          k, a[reg(function() return k end)][k] = 2, 9
          return k, f(), a[1][1], a[1][2]
        end)()
        """

        assert {[2, 2, 9, nil], _} = Lua.eval!(lua, code)
      end

      test "a later read of the local in the same key sees the old value (#{path})", %{lua: lua} do
        code = """
        return (function()
          #{@prefix}
          local k = 1
          local a = {}
          k, a[k + (function() return k end)()] = 2, "v"
          return k, a[2], a[4]
        end)()
        """

        assert {[2, "v", nil], _} = Lua.eval!(lua, code)
      end

      test "a key read before a later closure captures it (#{path})", %{lua: lua} do
        code = """
        return (function()
          #{@prefix}
          local k = 1
          local a, b = {}, {}
          k, a[k], b[function() return k end] = 2, "v", 1
          return k, a[1], a[2]
        end)()
        """

        assert {[2, "v", nil], _} = Lua.eval!(lua, code)
      end

      test "closure in a value captures a target (#{path})", %{lua: lua} do
        code = """
        return (function()
          #{@prefix}
          local i, t = 1, {}
          local f
          i, t.x = 5, 7
          f = function() return i end
          i, t.y = 6, function() return i end
          return i, f(), t.y(), t.x
        end)()
        """

        assert {[6, 6, 6, 7], _} = Lua.eval!(lua, code)
      end

      test "closures in a loop body capture a fresh local each iteration (#{path})", %{lua: lua} do
        code = """
        return (function()
          #{@prefix}
          local fs, t = {}, {}
          for n = 1, 3 do
            local i = n
            i, t[function() return i end] = i * 10, n
            fs[n] = function() return i end
          end
          return fs[1](), fs[2](), fs[3]()
        end)()
        """

        assert {[10, 20, 30], _} = Lua.eval!(lua, code)
      end

      test "a closure in a key inside a while loop (#{path})", %{lua: lua} do
        code = """
        return (function()
          #{@prefix}
          local n, t, out = 0, {}, {}
          while n < 3 do
            local i = n
            local f
            local function reg(g) f = g return "k" end
            i, t[reg(function() return i end)] = i + 100, 1
            out[#out + 1] = f()
            n = n + 1
          end
          return out[1], out[2], out[3]
        end)()
        """

        assert {[100, 101, 102], _} = Lua.eval!(lua, code)
      end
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
