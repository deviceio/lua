defmodule Lua.VM.Stdlib.GsubReplacementTest do
  @moduledoc "Pins Lua 5.3 §6.4 `string.gsub` replacement values."
  use ExUnit.Case, async: true

  defp run(code) do
    {results, _lua} = Lua.eval!(Lua.new(), code)
    results
  end

  describe "table replacement" do
    test "a missing key keeps the whole match, not the first capture" do
      assert run(~S|return string.gsub("alo alo", "(.).", {a="AA", l="K"})|) == ["AAo AAo", 3]
      assert run(~S|return string.gsub("alo alo", "((.)(.?))", {al="AA", o=false})|) == ["AAo AAo", 4]
      assert run(~S|return string.gsub("alo alo", ".", {})|) == ["alo alo", 7]
    end

    test "a false value keeps the whole match" do
      assert run(~S|return string.gsub("abc", "(.)", {a=false, b="B"})|) == ["aBc", 3]
    end

    test "number values are inserted" do
      assert run(~S|return string.gsub("abc", ".", {a=1, b=2.5})|) == ["12.5c", 3]
    end

    test "a position capture is the key" do
      assert run(~S|return string.gsub("alo alo", "().", {"x", "yy", "zzz"})|) == ["xyyzzz alo", 7]
    end

    test "the lookup follows an __index function" do
      code = ~S|return string.gsub("hello", "l", setmetatable({}, {__index=function() return "L" end}))|
      assert run(code) == ["heLLo", 2]
    end

    test "the lookup follows an __index table" do
      code = ~S|return string.gsub("abc", ".", setmetatable({a="1"}, {__index={b="2"}}))|
      assert run(code) == ["12c", 3]
    end

    test "__index receives the replacement table and the first capture" do
      code = ~S"""
      local keys, t = {}, nil
      t = setmetatable({}, {__index=function(self, key)
        assert(self == t)
        keys[#keys + 1] = key
      end})
      local result = string.gsub("ab-cd", "(%a)%a", t)
      return result, table.concat(keys, ",")
      """

      assert run(code) == ["ab-cd", "a,c"]
    end

    test "heap writes made by __index survive an error it raises" do
      code = ~S"""
      local seen = 0
      local t = setmetatable({}, {__index=function() seen = seen + 1 if seen == 2 then error("stop", 0) end end})
      local ok, message = pcall(string.gsub, "abc", ".", t)
      return ok, message, seen
      """

      assert run(code) == [false, "stop", 2]
    end
  end

  # Expected values are those of the PUC-Lua reference interpreter.
  describe "number replacement" do
    test "is inserted as a string for each match" do
      assert run(~S|return string.gsub("abc", "b", 5)|) == ["a5c", 1]
      assert run(~S|return string.gsub("abc", ".", 3)|) == ["333", 3]
      assert run(~S|return string.gsub("abc", "b", 2.5)|) == ["a2.5c", 1]
      assert run(~S|return string.gsub("abc", "b", 3.0)|) == ["a3.0c", 1]
      assert run(~S|return string.gsub("abc", "b", -0.0)|) == ["a-0.0c", 1]
      assert run(~S|return string.gsub("abc", "b", -7)|) == ["a-7c", 1]
    end

    test "respects the match limit" do
      assert run(~S|return string.gsub("abc", "x", 5)|) == ["abc", 0]
      assert run(~S|return string.gsub("abc", "b", 5, 0)|) == ["abc", 0]
    end

    test "is written as tostring writes it" do
      for number <- ["1e100", "2^63", "1/3", "1/0", "-1/0"] do
        assert [true] = run(~s|return string.gsub("b", "b", #{number}) == tostring(#{number})|)
      end

      assert run(~S|return string.gsub("b", "b", 0/0)|) == ["nan", 1]
    end
  end

  describe "invalid replacement values" do
    for {source, type} <- [
          {~S|{a=true}|, "boolean"},
          {~S|{a={}}|, "table"},
          {~S|{a=print}|, "function"},
          {~S|setmetatable({}, {__index=function() return {} end})|, "table"},
          {~S|function() return {} end|, "table"},
          {~S|function() return true end|, "boolean"}
        ] do
      test "#{source} raises" do
        code = "return pcall(string.gsub, \"a\", \"a\", #{unquote(source)})"
        assert [false, message] = run(code)
        assert message =~ "invalid replacement value (a #{unquote(type)})"
      end
    end
  end

  test "a function replacement returning nil or false keeps the whole match" do
    assert run(~S|return string.gsub("alo alo", "(.).", function() return nil end)|) == ["alo alo", 3]
    assert run(~S|return string.gsub("alo alo", "(.).", function() return false end)|) == ["alo alo", 3]
    assert run(~S|return string.gsub("alo alo", "(.).", function() end)|) == ["alo alo", 3]
  end
end
