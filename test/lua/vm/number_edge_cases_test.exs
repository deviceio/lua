defmodule Lua.VM.NumberEdgeCasesTest do
  @moduledoc """
  Pins two departures from the reference implementation:

    * Lua 5.3 §3.4.7: the length of a string is its byte count; a string
      metatable's `__len` is never consulted.
    * Lua 5.3 §2.1 / `lua_rawset`: a table key may be any value except nil and
      NaN, so storing under a NaN key raises "table index is NaN" and storing
      under a nil key raises "table index is nil".
  """

  use ExUnit.Case, async: true

  defp run!(code) do
    {results, _lua} = Lua.eval!(Lua.new(), code)
    results
  end

  describe "length of a string" do
    test "ignores __len on the string metatable" do
      code = """
      getmetatable("").__len = function() return 99 end
      return #"abc"
      """

      assert run!(code) == [3]
    end

    test "ignores __len on the string metatable for a string in a variable" do
      code = """
      getmetatable("").__len = function() return 99 end
      local s = "hello"
      return #s
      """

      assert run!(code) == [5]
    end

    test "ignores __len inside a function that falls back to the interpreter" do
      code = """
      getmetatable("").__len = function() return 99 end
      local function f(x) return (x and 1 or 2), #x end
      return select(2, f("abcd"))
      """

      assert run!(code) == [4]
    end

    test "a table's __len is still honoured" do
      code = """
      getmetatable("").__len = function() return 99 end
      return #setmetatable({}, {__len = function() return 7 end})
      """

      assert run!(code) == [7]
    end
  end

  describe "NaN as a table key" do
    test "assigning through a NaN index raises" do
      assert_raise Lua.RuntimeException, ~r/table index is NaN/, fn ->
        run!("local t = {} t[0/0] = 1")
      end
    end

    test "rawset with a NaN key raises" do
      assert_raise Lua.RuntimeException, ~r/table index is NaN/, fn ->
        run!("rawset({}, 0/0, 1)")
      end
    end

    test "the error is catchable with pcall" do
      assert [false, message] = run!("local t = {} return pcall(function() t[0/0] = 1 end)")
      assert message =~ "table index is NaN"
    end

    test "reading a NaN key yields nil" do
      assert run!("local t = {} return t[0/0]") == [nil]
    end

    test "an existing table is left unchanged by the failed write" do
      code = "local t = {1} pcall(function() t[0/0] = 1 end) local k = next(t, 1) return k, #t"
      assert run!(code) == [nil, 1]
    end

    test "a __newindex handler may take a NaN key" do
      code = """
      local seen
      local t = setmetatable({}, {__newindex = function(_, k, v) seen = v end})
      t[0/0] = 5
      return seen
      """

      assert run!(code) == [5]
    end
  end

  describe "nil as a table key" do
    test "assigning through a nil index raises" do
      assert_raise Lua.RuntimeException, ~r/table index is nil/, fn ->
        run!("local t = {} t[nil] = 1")
      end
    end

    test "assigning through a nil variable raises" do
      assert_raise Lua.RuntimeException, ~r/table index is nil/, fn ->
        run!("local t, k = {} t[k] = 1")
      end
    end

    test "assigning nil through a nil index still raises" do
      assert_raise Lua.RuntimeException, ~r/table index is nil/, fn ->
        run!("local t = {} t[nil] = nil")
      end
    end

    test "rawset with a nil key raises" do
      assert_raise Lua.RuntimeException, ~r/table index is nil/, fn ->
        run!("rawset({}, nil, 1)")
      end
    end

    test "the error is catchable with pcall" do
      assert [false, message] = run!("local t = {} return pcall(function() t[nil] = 1 end)")
      assert message =~ "table index is nil"
    end

    test "reading a nil key yields nil" do
      assert run!("local t = {} return t[nil]") == [nil]
    end

    test "an existing table is left unchanged by the failed write" do
      code = "local t = {1} pcall(function() t[nil] = 1 end) local k = next(t, 1) return k, #t"
      assert run!(code) == [nil, 1]
    end

    test "a __newindex handler may take a nil key" do
      code = """
      local seen, called
      local t = setmetatable({}, {__newindex = function(_, k, v) called = true seen = v end})
      t[nil] = 5
      return called, seen
      """

      assert run!(code) == [true, 5]
    end

    test "a table constructor with a nil key raises" do
      assert_raise Lua.RuntimeException, ~r/table index is nil/, fn ->
        run!("local t = {[nil] = 1}")
      end
    end

    test "a table constructor with a NaN key raises" do
      assert_raise Lua.RuntimeException, ~r/table index is NaN/, fn ->
        run!("local t = {[0/0] = 1}")
      end
    end

    test "a constructor with a computed nil key raises" do
      assert_raise Lua.RuntimeException, ~r/table index is nil/, fn ->
        run!("local k local t = {[k] = 1}")
      end
    end

    test "a nil key raises inside a function that falls back to the interpreter" do
      code = """
      local function f(t, k) return (k and 1 or 2), (function() t[k] = 1 end)() end
      return pcall(f, {}, nil)
      """

      assert [false, message] = run!(code)
      assert message =~ "table index is nil"
    end
  end
end
