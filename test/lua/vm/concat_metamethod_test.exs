defmodule Lua.VM.ConcatMetamethodTest do
  @moduledoc """
  Pins when `..` consults `__concat` (Lua 5.3 §3.4.6): only if an operand is
  neither a string nor a number.
  """

  use ExUnit.Case, async: true

  @override """
  getmetatable("").__concat = function(a, b) return type(a) .. "/" .. type(b) end
  """

  # The function body runs compiled; the chunk that reads globals is interpreted.
  defp both(a, b) do
    {from_function, _} = Lua.eval!(@override <> "return (function(a, b) return a .. b end)(#{a}, #{b})")
    {from_chunk, _} = Lua.eval!(@override <> "a, b = #{a}, #{b} return a .. b")

    [from_function, from_chunk]
  end

  test "only an operand that is neither a string nor a number reaches `__concat`" do
    cases = [
      {~s("x"), "1", "x1"},
      {"1", ~s("x"), "1x"},
      {"1", "2", "12"},
      {~s("x"), "1.5", "x1.5"},
      {"-0.0", ~s("x"), "-0.0x"},
      {"math.huge", "1", "inf1"},
      {~s("x"), "true", "string/boolean"},
      {"nil", ~s("x"), "nil/string"},
      {~s("x"), "{}", "string/table"},
      {~s("x"), "print", "string/function"}
    ]

    for {a, b, expected} <- cases, got <- both(a, b) do
      assert got == [expected], "#{a} .. #{b} gave #{inspect(got)}"
    end
  end
end
