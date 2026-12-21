defmodule Lua.VM.GenericForIteratorTest do
  @moduledoc """
  A generic `for` adjusts its explist to exactly three values: the iterator
  function, the invariant state and the control value (Lua 5.3 §3.3.5).

  A single expression that is not a call, such as a local, an upvalue, a table
  field or a function literal, is the iterator function, with nil state and
  control, whatever happens to sit in the registers around it. Missing values
  are nil and extra expressions are evaluated and dropped. A call or `...` in
  last position expands to fill the remaining values; anywhere else, and when
  parenthesised, it is cut to one value (§3.4.11). Expressions are evaluated
  left to right.

  Every case runs on the bytecode dispatcher and on the interpreter fallback.
  Expected values were checked against PUC-Lua 5.5 where it accepts the
  program.
  """

  use ExUnit.Case, async: true

  alias Lua.Compiler
  alias Lua.Compiler.Prototype
  alias Lua.Parser
  alias Lua.VM

  defp run(code, engine) do
    {:ok, ast} = Parser.parse(code)
    {:ok, proto} = Compiler.compile(ast, source: "for_iter.lua")
    proto = if engine == :interpreter, do: strip(proto), else: proto
    {:ok, results, _state} = VM.execute(proto, Lua.new().state)
    results
  end

  defp strip(%Prototype{} = proto), do: %{proto | bytecode: nil, prototypes: Enum.map(proto.prototypes, &strip/1)}

  defp check(code, expected) do
    for engine <- [:dispatcher, :interpreter] do
      assert run(code, engine) == expected, "engine: #{engine}"
    end
  end

  test "the dispatcher really compiles the chunk" do
    {:ok, ast} = Parser.parse("local f = function() end for _ in f do end")
    {:ok, proto} = Compiler.compile(ast, source: "for_iter.lua")
    assert proto.bytecode
  end

  describe "a recursive local function iterating over itself" do
    test "local function" do
      check(
        """
        local n = 0
        local function it() n = n + 1 if n < 3 then for _ in it do end end end
        for _ in it do end
        return n
        """,
        [3]
      )
    end

    test "local declared, then assigned a function" do
      check(
        """
        local n = 0
        local it
        it = function() n = n + 1 if n < 3 then for _ in it do end end end
        for _ in it do end
        return n
        """,
        [3]
      )
    end

    test "from a nested closure" do
      check(
        """
        local n = 0
        local function it()
          n = n + 1
          if n < 3 then local g = function() for _ in it do end end g() end
        end
        for _ in it do end
        return n
        """,
        [3]
      )
    end

    test "two for loops deep" do
      check(
        """
        local n = 0
        local function it() n = n + 1 if n < 4 then for _ in it do for _ in it do end end end end
        for _ in it do end
        return n
        """,
        [4]
      )
    end

    test "mutual recursion" do
      check(
        """
        local n = 0
        local a, b
        function a() n = n + 1 if n < 4 then for _ in b do end end end
        function b() n = n + 1 if n < 4 then for _ in a do end end end
        for _ in a do end
        return n
        """,
        [4]
      )
    end

    test "inside a while and a repeat" do
      check(
        """
        local n = 0
        local function it()
          n = n + 1
          if n < 3 then
            local i = 0
            while i < 1 do repeat for _ in it do end until true i = i + 1 end
          end
        end
        for _ in it do end
        return n
        """,
        [3]
      )
    end

    test "a local that shadows the function name is the one iterated" do
      check(
        """
        local n = 0
        local function it() local it = function() n = n + 100 end for _ in it do end end
        for _ in it do end
        it()
        return n
        """,
        [200]
      )
    end
  end

  describe "other single-expression iterators" do
    test "an upvalue that is not the enclosing function" do
      check(
        """
        local n = 0
        local f = function() n = n + 1 end
        local function g() for _ in f do end end
        g()
        return n
        """,
        [1]
      )
    end

    test "a parameter" do
      check(
        """
        local n = 0
        local function w(it) for _ in it do end end
        w(function() n = n + 1 end)
        return n
        """,
        [1]
      )
    end

    test "a table field" do
      check(
        """
        local n = 0
        local t = {f = function() n = n + 1 end}
        for _ in t.f do end
        return n
        """,
        [1]
      )
    end

    test "a global" do
      check("n = 0 function it() n = n + 1 end for _ in it do end return n", [1])
    end

    test "a local inside another numeric loop" do
      check(
        """
        local n = 0
        local function it() n = n + 1 end
        for i = 1, 2 do for _ in it do end end
        return n
        """,
        [2]
      )
    end

    test "a function literal" do
      check("local n = 0 for _ in function() n = n + 1 end do end return n", [1])
    end
  end

  describe "state and control values are nil" do
    test "stale registers from an earlier block do not reach the iterator" do
      check(
        """
        local c = 0
        local it = function(s, v) if not v then c = c + 1 return 1 end end
        do local x, y, z, w = 1, 2, 3, 4 end
        for k in it do end
        return c
        """,
        [1]
      )
    end

    test "the iterator receives nil state and nil control on its first call" do
      check(
        """
        local seen
        local it = function(s, v) seen = {s, v, select("#", s, v)} end
        local p, q, r = 7, 8, 9
        for k in it do end
        return seen[1], seen[2], seen[3]
        """,
        [nil, nil, 2]
      )
    end

    test "an unrelated local is not taken for the iterator" do
      check(
        """
        local it = function() return nil end
        local x = 5
        for _ in it do end
        return x
        """,
        [5]
      )
    end
  end

  describe "explists of several expressions" do
    test "two expressions leave the control value nil" do
      check(
        """
        local seen
        local it = function(s, c) seen = {s, c} end
        local p, q, r = 7, 8, 9
        for k, v in it, "S" do end
        return seen[1], seen[2]
        """,
        ["S", nil]
      )
    end

    test "two expressions ignore stale registers" do
      check(
        """
        local c = 0
        local it = function(s, v) if v == nil then c = c + 1 return 1 end end
        do local x, y, z, w = 1, 2, 3, 4 end
        for k in it, "S" do end
        return c
        """,
        [1]
      )
    end

    test "four expressions evaluate and drop the extras" do
      check(
        """
        local seen, side = nil, 0
        local it = function(s, c) seen = {s, c} end
        local function se() side = side + 1 return nil end
        for k in it, "S", "C", se(), se() do end
        return seen[1], seen[2], side
        """,
        ["S", "C", 2]
      )
    end

    test "a non-nil fourth expression is dropped" do
      check(
        """
        local seen
        local it = function(s, c) seen = {s, c} end
        for k in it, "S", "C", "extra" do end
        return seen[1], seen[2]
        """,
        ["S", "C"]
      )
    end

    test "a call in last position after one expression supplies state and control" do
      check(
        """
        local seen
        local it = function(s, c) seen = {s, c} end
        local function mk() return "S", "C", nil end
        for k in it, mk() do end
        return seen[1], seen[2]
        """,
        ["S", "C"]
      )
    end

    test "a call in last position after two expressions supplies the control" do
      check(
        """
        local seen
        local it = function(s, c) seen = {s, c} end
        local function mk() return "C", nil end
        for k in it, "S", mk() do end
        return seen[1], seen[2]
        """,
        ["S", "C"]
      )
    end

    test "a call in last position after three expressions runs once and is dropped" do
      check(
        """
        local seen, side = nil, 0
        local it = function(s, c) seen = {s, c} end
        local function mk() side = side + 1 return nil end
        for k in it, "S", "C", mk() do end
        return seen[1], seen[2], side
        """,
        ["S", "C", 1]
      )
    end

    test "a call that is not last is cut to one value" do
      check(
        """
        local seen
        local it = function(s, c) seen = {s, c} end
        local function mk() return "A", "B" end
        for k in it, mk(), "C" do end
        return seen[1], seen[2]
        """,
        ["A", "C"]
      )
    end

    test "a lone call that returns one value pads state and control with nil" do
      check(
        """
        local seen
        local function mk() return function(s, c) seen = {s, c, select("#", s, c)} end end
        for k in mk() do end
        return seen[1], seen[2], seen[3]
        """,
        [nil, nil, 2]
      )
    end

    test "a later expression writing a local an earlier one read does not change what was read" do
      check(
        """
        local seen
        local it = function(s, c) seen = {s, c} end
        local x = "old"
        local function bump() x = "new" return "C" end
        for k in it, x, bump() do end
        return seen[1], seen[2], x
        """,
        ["old", "C", "new"]
      )
    end

    test "a method call in last position expands" do
      check(
        """
        local seen
        local it = function(s, c) seen = {s, c} end
        local o = {mk = function(self) return "S", "C" end}
        for k in it, o:mk() do end
        return seen[1], seen[2]
        """,
        ["S", "C"]
      )
    end
  end

  describe "a parenthesised call" do
    test "is truncated to its first value" do
      check(
        """
        local seen, n = nil, 0
        local function mk() return function(s, c) n = n + 1 seen = {s, c} end, "S", "C" end
        for x in (mk()) do end
        return n, seen[1], seen[2]
        """,
        [1, nil, nil]
      )
    end

    test "a bare call still supplies all three values" do
      check(
        """
        local seen
        local function mk() return function(s, c) seen = {s, c} end, "S", "C" end
        for x in mk() do end
        return seen[1], seen[2]
        """,
        ["S", "C"]
      )
    end

    test "in last position supplies one value" do
      check(
        """
        local seen
        local it = function(s, c) seen = {s, c} end
        local function mk() return "S", "C" end
        for k in it, (mk()) do end
        return seen[1], seen[2]
        """,
        ["S", nil]
      )
    end
  end

  describe "a vararg in last position" do
    test "alone supplies the iterator, state and control" do
      check(
        """
        local seen, n = nil, 0
        local function w(...) for k in ... do end end
        w(function(s, c) n = n + 1 seen = {s, c} end, "S", "C")
        return n, seen[1], seen[2]
        """,
        [1, "S", "C"]
      )
    end

    test "after one expression supplies state and control" do
      check(
        """
        local seen
        local it = function(s, c) seen = {s, c} end
        local function w(...) for k in it, ... do end end
        w("S", "C", nil)
        return seen[1], seen[2]
        """,
        ["S", "C"]
      )
    end

    test "with no values pads with nil" do
      check(
        """
        local seen
        local it = function(s, c) seen = {s, c} end
        local function w(...) for k in it, "S", ... do end end
        w()
        return seen[1], seen[2]
        """,
        ["S", nil]
      )
    end

    test "after three expressions is dropped" do
      check(
        """
        local seen
        local it = function(s, c) seen = {s, c} end
        local function w(...) for k in it, "S", "C", ... do end end
        w(nil)
        return seen[1], seen[2]
        """,
        ["S", "C"]
      )
    end
  end

  describe "unchanged behaviour" do
    test "a call that yields three values" do
      check("local c = 0 for k in pairs({1, 2}) do c = c + 1 end return c", [2])
    end

    test "a parenthesised call keeps its first value as the iterator" do
      check("local n = 0 local function it() n = n + 1 end for _ in (it) do end return n", [1])
    end

    test "numeric for bounds may call the recursive function" do
      check(
        """
        local n = 0
        local function f() n = n + 1 if n < 3 then for i = 1, (f() or 1) do end end return 1 end
        f()
        return n
        """,
        [3]
      )
    end
  end
end
