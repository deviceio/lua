defmodule Lua.VM.Stdlib.NanTest do
  use ExUnit.Case, async: true

  defp eval(script) do
    {results, _lua} = Lua.eval!(Lua.new(), "local nan = 0/0\n" <> script)
    results
  end

  describe "string.format with NaN" do
    test "%s writes the number, plain and with a width or precision" do
      assert eval("return string.format('%s|%s', nan, 1)") == ["nan|1"]
      assert eval("return string.format('%5s|%.2s', nan, nan)") == ["  nan|na"]
    end
  end

  describe "ordered comparison" do
    test "NaN against a number is false" do
      assert eval("local x = nan return x < 1, x <= 1, x > 1, x >= 1, nan <= nan, 1 < nan") ==
               [false, false, false, false, false, false]
    end

    test "NaN against another type raises as any number does" do
      for {expression, message} <- [
            {"nan < 'a'", "attempt to compare number with string"},
            {"nan > 'a'", "attempt to compare string with number"},
            {"'a' <= nan", "attempt to compare string with number"},
            {"nan >= {}", "attempt to compare table with number"},
            {"nan < nil", "attempt to compare number with nil"}
          ] do
        assert "return select(2, pcall(function() return #{expression} end))"
               |> eval()
               |> hd() =~ message
      end
    end

    test "a metamethod on the other operand is still tried" do
      script = """
      local t = setmetatable({}, {__lt = function() return true end, __le = function() return true end})
      return nan < t, t <= nan
      """

      assert eval(script) == [true, true]
    end
  end

  describe "rawequal" do
    test "NaN is not equal to itself" do
      assert eval("return rawequal(nan, nan), rawequal(nan, 1)") == [false, false]
    end

    test "an integer equals the float with the same value" do
      assert eval("return rawequal(1, 1.0), rawequal(1, 2)") == [true, false]
    end
  end

  describe "rawequal on functions" do
    test "tells apart closures that differ only in the type of a constant" do
      assert eval("return rawequal(function() return 1 end, function() return 1.0 end)") == [false]
    end
  end

  describe "string.pack and string.unpack" do
    test "unpack reads NaN bytes of either width, order and sign" do
      script = ~S"""
      local function is_nan(x) return x ~= x end
      return is_nan((string.unpack(">d", "\x7f\xf8\0\0\0\0\0\0"))),
             is_nan((string.unpack("<d", "\0\0\0\0\0\0\xf8\xff"))),
             is_nan((string.unpack(">f", "\x7f\xc0\0\0"))),
             is_nan((string.unpack("<f", "\x01\0\x80\x7f")))
      """

      assert eval(script) == [true, true, true, true]
    end

    test "NaN survives a round trip" do
      script = """
      local d = string.unpack("d", string.pack("d", nan))
      local f = string.unpack(">f", string.pack(">f", nan))
      return d ~= d, f ~= f, math.type(d), #string.pack("n", nan)
      """

      assert eval(script) == [true, true, "float", 8]
    end
  end
end
