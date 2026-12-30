defmodule Lua.FragmentPreparedTest do
  @moduledoc """
  A template whose holes all take values is compiled with its module. Running it
  is to be the same as filling the template and compiling that.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Lua, only: [sigil_LUA: 2]

  alias Lua.Fragment

  @unlimited %{max_source_bytes: :infinity, max_nesting_depth: :infinity}

  defp templates(a, b) do
    [
      ~LUA|return #{a}, #{b}|,
      ~LUA|return (#{a}), #{b} == #{a}|,
      ~LUA|local x = #{a}
           return x == #{b}|,
      ~LUA|local x = ...
           return x == #{a}, x ~= #{b}|,
      ~LUA|return {#{a}, key = #{b}, [1 + 1] = #{a}}|,
      ~LUA|return function() return #{a}, function() return #{b} end end|,
      ~LUA|if #{a} then return #{b} elseif #{b} then return #{a} end
           return "neither"|,
      ~LUA|local t = {}
           t.x = #{a}
           t[1] = #{b}
           return t.x, t[1]|,
      ~LUA|return pcall(function() return #{a} + 1 end)|,
      ~LUA|return pcall(function() return #{a} < #{b} end)|,
      ~LUA|return pcall(function() local x = 1 return x - #{a}, x * #{b}, x <= #{a} end)|,
      ~LUA|return pcall(function() return (#{a}).field end)|,
      ~LUA|return select("#", #{a}), type(#{b}), not #{a}, #{a} or #{b}, #{a} and #{b}|,
      ~LUA|for i = 1, 3 do if i == #{a} then return i end end
           goto done
           ::done::
           return #{b}|
    ]
  end

  defp value do
    one_of([
      constant(nil),
      boolean(),
      integer(),
      float(),
      string(:printable, max_length: 8),
      binary(max_length: 8)
    ])
  end

  defp outcome(chunk) do
    {values, _lua} = Lua.eval!(Lua.new(), chunk, decode: false)

    Enum.map(values, fn
      value when is_tuple(value) or is_struct(value) -> :reference
      value -> value
    end)
  rescue
    error in [Lua.RuntimeException] -> {:error, Exception.message(error), error.line}
  end

  property "a prepared template runs as the filled one does" do
    check all(a <- value(), b <- value()) do
      for fragment <- templates(a, b) do
        prepared = Fragment.to_chunk(fragment, nil, @unlimited)
        filled = Fragment.to_chunk(%{fragment | prepared: nil}, nil, @unlimited)

        assert outcome(prepared) === outcome(filled)
      end
    end
  end

  test "the templates above are prepared" do
    assert Enum.all?(templates(1, "a"), & &1.prepared)
  end

  test "a value that is no constant is compiled with the template" do
    a = [1, 2]
    fragment = ~LUA|return #{a}|

    refute fragment.prepared
    assert {[[{1, 1}, {2, 2}]], _lua} = Lua.eval!(Lua.new(), fragment)
  end

  test "a hole that does not take a value is not prepared" do
    name = "x"
    refute ~LUA|local #{name} = 1|.prepared
    refute ~LUA|#{name} = 1|.prepared
    refute ~LUA|return t[#{name}]|.prepared
    refute ~LUA|return {[#{name}] = 1}|.prepared
    piece = ~LUA|return 1|
    refute ~LUA|#{piece}|.prepared
  end

  test "a labelled piece keeps its label" do
    a = 1
    piece = Fragment.label(~LUA|error("no " .. #{a})|, "check")

    assert_raise Lua.RuntimeException, ~r/check/, fn -> Lua.eval!(Lua.new(), piece) end
  end

  test "the state's limits hold for a prepared template" do
    a = 1
    fragment = ~LUA|return function() return function() return #{a} end end|

    assert_raise Lua.CompilerException, fn -> Lua.eval!(Lua.new(max_nesting_depth: 2), fragment) end
    assert_raise Lua.CompilerException, fn -> Lua.eval!(Lua.new(max_source_bytes: 8), fragment) end
  end
end
