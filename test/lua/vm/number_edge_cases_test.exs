defmodule Lua.VM.NumberEdgeCasesTest do
  @moduledoc """
  Pins two departures from the reference implementation:

    * Lua 5.3 §3.4.7: the length of a string is its byte count; a string
      metatable's `__len` is never consulted.
    * Lua 5.3 §2.1 / `lua_rawset`: a table key may be any value except nil and
      NaN, so storing under a NaN key raises "table index is NaN".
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
end
