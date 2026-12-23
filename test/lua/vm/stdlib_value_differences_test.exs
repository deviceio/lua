defmodule Lua.VM.StdlibValueDifferencesTest do
  use ExUnit.Case, async: true

  defp eval(script, lua \\ Lua.new()) do
    {results, _lua} = Lua.eval!(lua, script)
    results
  end

  describe "utf8.offset(s, 0, #s + 1)" do
    test "is the position after the string" do
      assert eval(~S|local s = "h\u{e9}" return utf8.offset(s, 0, #s + 1)|) == [4]
      assert eval(~S|return utf8.offset("", 0, 1)|) == [1]
    end

    test "is the same under an instruction budget" do
      lua = Lua.new(max_instructions: 1_000)

      assert eval(~S|local s = "h\u{e9}" return utf8.offset(s, 0, #s + 1)|, lua) == [4]
    end
  end

  describe "a NaN replacement in string.gsub" do
    test "from a table or a function is written as text" do
      assert eval(~S|return (string.gsub("abc", "b", {b = 0/0}))|) == ["ananc"]
      assert eval(~S|return (string.gsub("abc", "b", function() return 0/0 end))|) == ["ananc"]
    end
  end

  describe "a string as __index" do
    @table ~S|local t = setmetatable({}, {__index = "xyz"}) |

    test "looks the key up through the string metatable" do
      assert eval(@table <> "return t.upper == string.upper, t.zzz, t[1]") == [true, nil, nil]
    end

    test "works further down a chain" do
      assert eval(@table <> "return setmetatable({}, {__index = t}).upper == string.upper") == [true]
    end

    test "works on a gsub replacement table" do
      assert eval(@table <> ~S|return (string.gsub("abc def", "%a+", t))|) == ["abc def"]

      assert eval(@table <> ~S|return select(2, pcall(string.gsub, "len", "%a+", t))|) == [
               "invalid replacement value (a function)"
             ]
    end

    test "stops when a metatable makes the chain endless" do
      script = ~S|getmetatable("").__index = "loop" | <> @table <> "return pcall(function() return t.x end)"

      assert [false, message] = eval(script)
      assert message =~ "'__index' chain too long"
    end

    test "a value with no metatable there is still an error" do
      script = "local t = setmetatable({}, {__index = 5}) return pcall(function() return t.x end)"

      assert [false, message] = eval(script)
      assert message =~ "attempt to index a number value"
    end
  end
end
