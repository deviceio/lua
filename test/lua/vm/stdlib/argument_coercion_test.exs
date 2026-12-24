defmodule Lua.VM.Stdlib.ArgumentCoercionTest do
  @moduledoc "Pins Lua 5.3 §3.4.3 coercion of standard library arguments."

  use ExUnit.Case, async: true

  defp eval(code, lua \\ Lua.new()) do
    {results, _lua} = Lua.eval!(lua, "return #{code}")
    results
  end

  defp error_of(code, lua \\ Lua.new()) do
    assert [false, message] = eval("pcall(function() return #{code} end)", lua)
    message
  end

  describe "a number where a string is expected" do
    for {code, expected} <- [
          {"string.len(123)", [3]},
          {"string.upper(12)", ["12"]},
          {"string.lower(12)", ["12"]},
          {"string.reverse(123)", ["321"]},
          {"string.sub(12345, 2, 3)", ["23"]},
          {"string.find(12345, 3)", [3, 3]},
          {"string.match(12345, 34)", ["34"]},
          {"string.gsub(121, 1, 3)", ["323", 2]},
          {"string.rep(1, 3)", ["111"]},
          {"string.rep('a', 3, 0)", ["a0a0a"]},
          {"string.byte(10)", [49]},
          {"utf8.len(123)", [3]},
          {"table.concat({1, 2}, 0)", ["102"]}
        ] do
      test code do
        assert eval(unquote(code)) == unquote(Macro.escape(expected))
      end
    end

    test "a float gets the same text as tostring" do
      for float <- ["1.5", "3.0", "-0.0", "1e100", "2^63", "1/0"] do
        assert eval("string.upper(#{float}) == string.upper(tostring(#{float}))") == [true]
        assert eval("string.len(#{float}) == #tostring(#{float})") == [true]
      end
    end
  end

  describe "a numeral string or integral float where a number is expected" do
    for {code, expected} <- [
          {"string.rep('x', '3')", ["xxx"]},
          {"string.rep('x', 3.0)", ["xxx"]},
          {"string.sub('hello', '2')", ["ello"]},
          {"('x'):rep('2')", ["xx"]},
          {"math.floor('3.7')", [3]},
          {"math.abs('-2')", [2]},
          {"select('2', 'a', 'b')", ["b"]},
          {"table.unpack({1, 2, 3}, '2', 3.0)", [2, 3]},
          {"utf8.char('65', 66.0)", ["AB"]},
          {"string.format('%d', '10')", ["10"]}
        ] do
      test code do
        assert eval(unquote(code)) == unquote(Macro.escape(expected))
      end
    end
  end

  describe "values that do not convert" do
    for {code, message} <- [
          {"string.len({})", "string expected, got table"},
          {"string.len(nil)", "string expected, got nil"},
          {"string.rep('x', 3.5)", "number has no integer representation"},
          {"string.rep('x', 'three')", "number expected, got string"},
          {"math.floor(true)", "number expected, got boolean"},
          {"rawget()", "table expected, got no value"},
          {"table.insert({})", "wrong number of arguments to 'insert'"},
          {"string.format('%q', {})", "bad argument #2"},
          {"assert()", "value expected"},
          {"(12):len()", "attempt to index a number value"}
        ] do
      test code do
        assert error_of(unquote(code)) =~ unquote(message)
      end
    end
  end

  test "a numeric string is rounded as a float" do
    for function <- ["floor", "ceil", "abs", "modf"] do
      assert eval("(math.#{function}('9007199254740993'))") == eval("(math.#{function}(9007199254740993.0))")
    end

    assert eval("math.fmod('9007199254740993', 10)") == [2.0]
  end

  test "a userdata is named in the error" do
    lua = Lua.set!(Lua.new(), [:handle], {:userdata, :anything})

    assert error_of("select(handle)", lua) =~ "number expected, got userdata"
    assert error_of("string.len(handle)", lua) =~ "string expected, got userdata"
  end

  test "max_string_bytes applies to a coerced value" do
    lua = Lua.new(max_string_bytes: 8)

    assert error_of("string.rep(12345, 2)", lua) =~ "resulting string too large"
    assert error_of("string.gsub(11111111, 1, 22)", lua) =~ "resulting string too large"
  end
end
