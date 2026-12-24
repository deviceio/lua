defmodule Lua.BareReturnTest do
  @moduledoc """
  A `return` with no expressions gives the caller no values (Lua 5.3 §3.3.4),
  not one `nil`, in every place a caller can count them.
  """

  use ExUnit.Case, async: true

  alias Lua.Compiler
  alias Lua.Parser

  # `f` returns through a bare `return`. The second body uses `and`, which the
  # dispatcher does not encode, so that `f` runs in the interpreter.
  @engines [
    dispatcher: "local function f() return end",
    interpreter: "local function f(x) local y = x and 1 return end"
  ]

  defp eval(code) do
    {results, _lua} = Lua.eval!(Lua.new(exclude: [[:load]]), code)
    results
  end

  test "the two bodies run on different engines" do
    for {engine, source} <- @engines do
      {:ok, ast} = Parser.parse(source)
      {:ok, %{prototypes: [f]}} = Compiler.compile(ast)

      assert is_nil(f.bytecode) == (engine == :interpreter)
    end
  end

  for {engine, f} <- @engines do
    describe "from a function run by the #{engine}" do
      @f f

      for {name, code, expected} <- [
            {"select('#')", "return select('#', f())", [0]},
            {"table.pack", "return table.pack(f()).n", [0]},
            {"a table constructor", "return #({f()}), select('#', table.unpack({f()}))", [0, 0]},
            {"a list of locals", "local a, b = f() return a, b", [nil, nil]},
            {"an assignment", "local a, b = 1, 2 a, b = f() return a, b", [nil, nil]},
            {"a single local", "local a = f() return a", [nil]},
            {"parentheses, which make one value", "return select('#', (f()))", [1]},
            {"the last argument", "local function n(...) return select('#', ...) end return n(f()), n(1, f())", [0, 1]},
            {"the last expression of a return", "return 1, f()", [1]},
            {"a tail call", "local function g() return f() end return select('#', g())", [0]},
            {"pcall", "return select('#', pcall(f))", [1]},
            {"xpcall", "return select('#', xpcall(f, print))", [1]},
            {"__call", "local t = setmetatable({}, {__call = f}) return select('#', t())", [0]},
            {"__index, which takes one value", "local t = setmetatable({}, {__index = f}) return t.x", [nil]},
            {"__add, which takes one value", "local t = setmetatable({}, {__add = f}) return t + 1", [nil]},
            {"__lt, which takes one value", "local t = setmetatable({}, {__lt = f}) return not (t < t)", [true]},
            {"a for iterator", "local n = 0 for _ in f do n = n + 1 end return n", [0]},
            {"a sort comparator", "local t = {2, 1} table.sort(t, f) return #t", [2]},
            {"a gsub replacement", "return (string.gsub('abc', 'b', f))", ["abc"]},
            {"a load reader", "return type(load(f))", ["function"]}
          ] do
        @code code
        @expected expected

        test name do
          assert eval(@f <> "\n" <> @code) == @expected
        end
      end

      test "a function that needs a value says it got none" do
        assert_raise Lua.RuntimeException, ~r/value expected/, fn -> eval(@f <> "\nreturn type(f())") end
      end
    end
  end

  test "the host gets no values from a function" do
    {_, lua} = Lua.eval!(Lua.new(), "function f() return end")

    assert {:ok, [], _lua} = Lua.call_function(lua, :f, [])
  end

  test "the host gets no values from a chunk" do
    assert eval("return") == []
    assert eval("return;") == []
    assert eval("do return end") == []
  end

  @tag :tmp_dir
  test "a required module that returns nothing is cached as true", %{tmp_dir: dir} do
    File.write!(Path.join(dir, "empty.lua"), "return")
    lua = Lua.set_lua_paths(Lua.new(sandboxed: []), Path.join(dir, "?.lua"))

    assert {[true, true], _} = Lua.eval!(lua, "return require('empty'), package.loaded.empty")
  end
end
