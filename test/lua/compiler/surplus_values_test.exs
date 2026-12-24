defmodule Lua.Compiler.SurplusValuesTest do
  @moduledoc """
  An assignment with more expressions than targets evaluates them all and drops
  the surplus (Lua 5.3 §3.3.3), whatever the last expression is.
  """

  use ExUnit.Case, async: true

  defp eval(code) do
    {results, _lua} = Lua.eval!(Lua.new(), code)
    results
  end

  for {name, code, expected} <- [
        {"a vararg beyond the targets", "local function f(...) g = 1, 2, ... return g end return f(9)", [1]},
        {"a vararg just past the targets", "local function f(...) g = 1, ... return g end return f(9)", [1]},
        {"locals as targets", "local function f(...) local a, b a, b = 1, 2, 3, ... return a, b end return f(9, 8)",
         [1, 2]},
        {"table fields as targets",
         "local function f(...) local t = {} t.x, t.y = 1, 2, 3, ... return t.x, t.y end return f()", [1, 2]},
        {"the values after the surplus vararg stay intact",
         "local function f(...) local a = 5 g = 1, ... return a, select('#', ...) end return f(7, 8, 9)", [5, 3]},
        {"a call beyond the targets still runs",
         "local n = 0 local function h() n = n + 1 return 3, 4 end g = 1, 2, h() return g, n", [1, 1]},
        {"a local list", "local function f(...) local a = 1, 2, ... return a end return f(9)", [1]}
      ] do
    @code code
    @expected expected

    test name do
      assert eval(@code) == @expected
    end
  end
end
