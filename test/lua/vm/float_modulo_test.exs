defmodule Lua.VM.FloatModuloTest do
  @moduledoc """
  Pins float `%` to PUC-Lua: C's `fmod`, moved to the divisor's side of zero.
  """

  use ExUnit.Case, async: true

  alias Lua.VM.Special

  # Operands arrive as arguments so that nothing is evaluated ahead of the call.
  # The function body runs compiled; the chunk that reads globals is interpreted.
  setup_all do
    {[compiled], lua} = Lua.eval!("return function(a, b) return a % b end", decode: false)

    %{lua: lua, compiled: compiled}
  end

  defp both(%{lua: lua, compiled: compiled}, a, b) do
    {:ok, [from_function], _} = Lua.call_function(lua, compiled, [a, b])
    {[from_chunk], _} = lua |> Lua.set!([:a], a) |> Lua.set!([:b], b) |> Lua.eval!("return a % b")

    [from_function, from_chunk]
  end

  # `===` does not tell the two zeros apart before OTP 27.
  defp bits(number) when is_float(number), do: <<number::float>>
  defp bits(other), do: other

  defp assert_mod(context, a, b, expected) do
    for got <- both(context, a, b) do
      assert bits(got) === bits(expected), "#{inspect(a)} % #{inspect(b)} gave #{inspect(got)}"
    end
  end

  test "keeps the remainder when the quotient is large", context do
    assert_mod(context, 1.0e16, 3.0, 1.0)
    assert_mod(context, 1.0e100, 3.0, 1.0)

    # and moves it to the divisor's side of zero
    assert_mod(context, 1.0e16, -3.0, -2.0)
    assert_mod(context, -1.0e16, 3.0, 2.0)
    assert_mod(context, -5.5, -2, -1.5)
  end

  test "keeps the remainder when the quotient rounds up to a whole number", context do
    assert_mod(context, 5.3, 1.0e-3, 9.99999999999712e-4)
    assert_mod(context, 1, 0.1, 0.09999999999999995)
  end

  test "gives a zero remainder the sign of the dividend, infinities included", context do
    assert_mod(context, -1, 0.5, Special.zero(true))
    assert_mod(context, -1.0, -1.0, Special.zero(true))
    assert_mod(context, 1, -0.5, Special.zero(false))
    assert_mod(context, Special.zero(true), :inf, Special.zero(true))

    assert_mod(context, 5, :inf, 5.0)
    assert_mod(context, -5, :inf, :inf)
    assert_mod(context, 5, :neg_inf, :neg_inf)
    assert_mod(context, -5, :neg_inf, -5.0)
    assert_mod(context, :inf, 2.0, :nan)
    assert_mod(context, 2.0, :nan, :nan)
    assert_mod(context, 2.0, 0.0, :nan)
  end
end
