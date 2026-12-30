defmodule Lua.FragmentPiecesTest do
  @moduledoc "A list of pieces stands for the pieces in order, and `parse/2` can take an expression only."

  use ExUnit.Case, async: true

  import Lua, only: [sigil_LUA: 2]

  alias Lua.Fragment

  test "everything that takes a piece takes a list of them" do
    pieces = [~LUA"total = #{1}", nil, false, [~LUA"total = total + #{2}"], ~LUA"return total"]

    assert {[3], _} = Lua.eval!(pieces)
    assert {[3], _} = Lua.eval!(Lua.new(), pieces)
    assert {:ok, [3], _} = Lua.eval(Lua.new(), pieces)
    assert {:ok, %Lua.Chunk{}} = Lua.parse_chunk(pieces)
    assert {%Lua.Chunk{} = chunk, lua} = Lua.load_chunk!(Lua.new(), pieces)
    assert {[3], _} = Lua.eval!(lua, chunk)
    assert Fragment.to_source(pieces) =~ "return total"
    assert {:ok, %Lua.Program{}} = Fragment.compile(pieces)
    assert {[3], _} = Lua.eval!(Fragment.label(pieces, "sum"))
  end

  test "a list holding something else is the caller's mistake" do
    assert_raise ArgumentError, ~r/made of statements/, fn -> Lua.eval!(Lua.new(), ["return 1"]) end
    assert_raise ArgumentError, ~r/made of statements/, fn -> Lua.eval(Lua.new(), [1]) end
  end

  test "false in a statement hole is nothing" do
    debug? = false

    assert {[1], _} =
             Lua.eval!(~LUA"""
             #{debug? && ~LUA|error("traced")|}
             return 1
             """)
  end

  test "parse/2 can take one expression and nothing else" do
    assert {:ok, %{kind: :expr}} = Fragment.parse("price * 2", as: :expression)
    assert {:ok, %{kind: :expr}} = Fragment.parse("notify(1)", as: :expression)

    for {text, got} <- [{"price = 0", "an assignment"}, {"local x = 1", "a local"}, {"", "nothing"}] do
      assert {:error, %Lua.CompilerException{errors: [message], line: line}} =
               Fragment.parse(text, as: :expression, file: "rule big")

      assert message =~ "expected one expression, got #{got}"
      assert message =~ "rule big"
      assert line in [1, nil]
    end

    assert {:error, %{errors: [_]}} = Fragment.parse("a, b", as: :expression)
    assert_raise ArgumentError, fn -> Fragment.parse("1", as: :block) end
  end

  test "text which is not Lua names its file and line" do
    error =
      assert_raise Lua.CompilerException, fn -> Fragment.parse!("price * ", file: "rule big", line: 7) end

    assert %{file: "rule big", line: 7} = error
    assert Exception.message(error) =~ "rule big:7:"
    assert Lua.format_exception(error) =~ "price *"
  end

  test "comments inside a table stay with their fields when holes add or take fields" do
    none = Fragment.splice([])
    two = Fragment.splice([1, 2])

    template = ~LUA"""
    return {
      -- head
      #{none}, -- gone
      #{two}, -- two
    }
    """

    assert Fragment.to_source(template) == "return {\n  -- head\n  -- gone\n  1,\n  2  -- two\n}\n"
  end

  test "an else which holes left empty is left out" do
    nothing = Fragment.splice([])

    assert Fragment.to_source(~LUA"if x then y() else #{nothing} end") == "if x then\n  y()\nend\n"
  end
end
