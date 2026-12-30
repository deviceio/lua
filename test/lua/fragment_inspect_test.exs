defmodule Lua.FragmentInspectTest do
  use ExUnit.Case, async: true

  import Lua

  alias Lua.Fragment

  test "a fragment shows its Lua on one line" do
    assert inspect(~LUA[return 1 + #{2}]) == "#Lua.Fragment<return 1 + 2>"
    assert inspect(~LUA[1 + #{2}]) == "#Lua.Fragment<1 + 2>"
    assert inspect(Fragment.splice([1, "a"])) == ~S(#Lua.Fragment<splice: 1, "a">)
  end

  test "a long fragment says how long it is and is cut short" do
    table = Map.new(1..100, &{"key#{&1}", &1})

    assert inspect(~LUA[local t = #{table}]) == "#Lua.Fragment<statements, 102 lines: local t = { ...>"
    assert String.length(inspect(~LUA[return #{String.duplicate("x", 500)}])) < 100
  end

  test "chunks and programs are shown by name and size" do
    assert inspect(~LUA[return 1]) == "#Lua.Chunk<return 1>"

    {:ok, chunk} = Lua.parse_chunk("local a = 1\nreturn a")
    assert inspect(chunk) == ~S(#Lua.Chunk<"-no-source-", 2 lines>)

    program = Fragment.compile!(~LUA[return #{1}])
    assert inspect(program) == ~S(#Lua.Program<"program", 1 line>)
  end

  test "a printed program breaks long tables and separates its steps" do
    fields = Map.new(1..20, &{"field#{&1}", &1})

    steps = [
      Fragment.label(~LUA[local t = #{fields}], "one"),
      Fragment.label(~LUA[return #{%{x: 1}}], "two")
    ]

    assert_raise ArgumentError, ~r/Lua.Fragment.join/, fn -> Fragment.compile!(steps) end

    program = Fragment.compile!(Fragment.join(steps))

    assert program.source =~ "local t = {\n  field1 = 1,\n"
    assert program.source =~ "}\n\nreturn {x = 1}\n"
    assert {[[{"x", 1}]], _} = Lua.eval!(Lua.new(), program)
  end

  test "statements where a value goes are shown as Lua" do
    piece = ~LUA[input.price = #{1}]

    error = assert_raise Fragment.Error, fn -> ~LUA[return #{piece}] end

    assert Exception.message(error) =~ "cannot put the statements `input.price = 1` where a value goes"
  end
end
