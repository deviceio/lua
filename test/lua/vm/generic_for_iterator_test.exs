defmodule Lua.VM.GenericForIteratorTest do
  @moduledoc """
  A generic `for` whose explist is one expression that is not a call, such as
  a local, an upvalue, a table field or a function literal, must take that
  value as its iterator function and nil as the state and control values
  (Lua 5.3 §3.3.5), whatever happens to sit in the registers around it.

  Every case runs on the bytecode dispatcher and on the interpreter fallback.
  Expected values were checked against PUC-Lua 5.5.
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
