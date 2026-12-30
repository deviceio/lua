defmodule Lua.EvalArgsTest do
  @moduledoc "The `:args` option of `Lua.eval!/3` and `Lua.eval/3`: what a script reads with `...`."
  use ExUnit.Case, async: true

  import Lua, only: [sigil_LUA: 2]

  test "a string, a chunk and a fragment read their arguments" do
    base = 1

    for script <- ["return ...", ~LUA|return ...|, ~LUA|return select(#{base}, ...)|] do
      assert {[1, "two", true, nil, [{1, 3}]], _lua} = Lua.eval!(Lua.new(), script, args: [1, "two", true, nil, [3]])
    end
  end

  test "functions and tables are encoded as for a call" do
    {[result, "Ada"], _lua} =
      Lua.eval!(Lua.new(), "local double, user = ... return double(21), user.name",
        args: [fn [n] -> [n * 2] end, %{name: "Ada"}]
      )

    assert result == 42
  end

  test "a reference of the state is passed as it is" do
    {[table], lua} = Lua.eval!(Lua.new(), "return {1}", decode: false)

    assert {[1], _lua} = Lua.eval!(lua, "local t = ... return t[1]", args: [table])
  end

  test "eval/3 takes arguments too" do
    assert {:ok, [3], _lua} = Lua.eval(Lua.new(), "local a, b = ... return a + b", args: [1, 2])
    assert {:error, %Lua.RuntimeException{}, _lua} = Lua.eval(Lua.new(), "local a = ... return a + 1", args: ["x"])
  end

  test "arguments survive a collection while the script runs" do
    script = """
    local t = ...
    for i = 1, 100 do local _ = {i} end
    collectgarbage()
    return t.a, select("#", ...)
    """

    assert {["b", 1], _lua} = Lua.eval!(Lua.new(), script, args: [%{a: "b"}])
  end

  test "the option takes a list" do
    assert_raise ArgumentError, fn -> Lua.eval(Lua.new(), "return ...", args: 1) end
  end
end
