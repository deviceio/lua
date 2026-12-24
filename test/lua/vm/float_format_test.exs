defmodule Lua.VM.FloatFormatTest do
  @moduledoc """
  A float becomes text as PUC-Lua writes it: `%.14g`, then `.0` when the result
  would read back as an integer. The expected strings are PUC-Lua 5.4's.
  """
  use ExUnit.Case, async: true

  import Bitwise

  alias Lua.VM.FloatFormat

  @tostring [
    {"0.1 + 0.2", "0.3"},
    {"0.1", "0.1"},
    {"100.0", "100.0"},
    {"0.0", "0.0"},
    {"-0.0", "-0.0"},
    {"1 / 3", "0.33333333333333"},
    {"1e-4", "0.0001"},
    {"0.000123", "0.000123"},
    {"1e-5", "1e-05"},
    {"-1.5e-7", "-1.5e-07"},
    {"99999999999999.0", "99999999999999.0"},
    {"1e14", "1e+14"},
    {"-1e15", "-1e+15"},
    {"123456789012345.0", "1.2345678901234e+14"},
    # Ties at the 14th digit go to the even digit, and then lose trailing zeros.
    {"12345678901234.5", "12345678901234.0"},
    {"99999999999999.5", "1e+14"},
    {"826640687933105.0", "8.266406879331e+14"},
    {"826640687933115.0", "8.2664068793312e+14"},
    {"2^63", "9.2233720368548e+18"},
    {"1e100", "1e+100"},
    # A subnormal has fewer digits of precision than its shortest form suggests.
    {"5e-324", "4.9406564584125e-324"},
    {"1.7976931348623157e308", "1.7976931348623e+308"}
  ]

  defp run(code) do
    {results, _} = Lua.eval!(Lua.new(), code)
    results
  end

  test "tostring" do
    for {expression, expected} <- @tostring do
      assert run("return tostring(#{expression})") == [expected], expression
    end
  end

  test "every way a float becomes text agrees" do
    code = ~S"""
    local v = 0.1 + 0.2
    return v .. "", "" .. v, string.format("%s", v), table.concat({v, v}, " "),
      string.rep("a", 2, v), string.pack("z", v),
      (string.gsub("x", "x", v)),
      (string.gsub("x", "x", function() return v end)),
      (string.gsub("x", "x", {x = v})),
      select(2, pcall(assert, false, v))
    """

    assert run(code) == ["0.3", "0.3", "0.3", "0.3 0.3", "a0.3a", "0.3\0", "0.3", "0.3", "0.3", 0.1 + 0.2]
  end

  test "error messages" do
    for code <- ["error(0.1 + 0.2)", "assert(false, 0.1 + 0.2)"] do
      error = assert_raise Lua.RuntimeException, fn -> run(code) end
      assert Exception.message(error) =~ "0.3"
      refute Exception.message(error) =~ "0.30000000000000004"
    end
  end

  test "float keys are matched by value, not by their text" do
    assert run("local t = {} t[0.1 + 0.2] = 1 t[0.3] = 2 return t[0.1 + 0.2], t[0.3]") == [1, 2]
  end

  test "string.format %g and %e" do
    cases = [
      {"%.14g", "0.1", "0.1"},
      {"%.17g", "0.1", "0.10000000000000001"},
      {"%g", "100.0", "100"},
      {"%g", "1000000.0", "1e+06"},
      {"%g", "1000005.0", "1e+06"},
      {"%g", "999999.5", "1e+06"},
      {"%g", "-0.0", "-0"},
      {"%.3g", "0.0001234567", "0.000123"},
      {"%.0g", "0.25", "0.2"},
      {"%#g", "1.0", "1.00000"},
      {"%#.3g", "100.0", "100."},
      {"%G", "1e-10", "1E-10"},
      {"%e", "2.5", "2.500000e+00"},
      {"%.0e", "2.5", "2e+00"},
      {"%#.0e", "2.5", "2.e+00"},
      {"%.13e", "1e100", "1.0000000000000e+100"},
      {"%#.0f", "3.0", "3."},
      {"%#.0f", "2.5", "2."},
      {"%#.0f", "-0.0", "-0."},
      {"%#06.0f", "7", "00007."},
      {"%.0f", "3.0", "3"}
    ]

    for {format, value, expected} <- cases do
      assert run("return string.format('#{format}', #{value})") == [expected], "#{format} of #{value}"
    end
  end

  test "tostring agrees with exact arithmetic on arbitrary floats" do
    :rand.seed(:exsss, {1, 2, 3})

    for _ <- 1..3_000, value <- floats() do
      text = FloatFormat.to_lua(value)
      assert {parsed, ""} = Float.parse(text)
      assert digits_of(parsed) == round_to_14(value), "#{inspect(value)} printed as #{text}"
    end
  end

  # A float from random bits (mostly long, huge or tiny), and one written with
  # few digits.
  defp floats do
    random =
      case <<:rand.uniform(1 <<< 64) - 1::64>> do
        <<f::float>> -> [f]
        _not_finite -> []
      end

    [(:rand.uniform(2_000_000) - 1_000_000) / Integer.pow(10, :rand.uniform(9) - 1) | random]
  end

  # The value rounded to 14 significant digits, ties to even, as
  # `{sign, digits, exponent}`, computed on the exact binary value.
  defp round_to_14(value) do
    <<sign::1, exp::11, fraction::52>> = <<value::float>>
    mantissa = if exp == 0, do: fraction, else: fraction + (1 <<< 52)
    power = max(exp, 1) - 1075
    {num, den} = {mantissa <<< max(power, 0), 1 <<< max(-power, 0)}

    if num == 0, do: {sign, 0, 0}, else: round_to_14(sign, num, den, 0)
  end

  # Scale by ten until the quotient has exactly 14 digits.
  defp round_to_14(sign, num, den, exponent) do
    quotient = div(num, den)

    cond do
      quotient >= Integer.pow(10, 14) ->
        round_to_14(sign, num, den * 10, exponent + 1)

      quotient < Integer.pow(10, 13) ->
        round_to_14(sign, num * 10, den, exponent - 1)

      true ->
        twice = 2 * rem(num, den)
        up = if twice > den or (twice == den and rem(quotient, 2) == 1), do: 1, else: 0
        normalise(sign, quotient + up, exponent)
    end
  end

  defp normalise(sign, digits, exponent) when rem(digits, 10) == 0, do: normalise(sign, div(digits, 10), exponent + 1)
  defp normalise(sign, digits, exponent), do: {sign, digits, exponent}

  # The decimal digits of a float's shortest form, in the same shape.
  defp digits_of(value) when value == 0.0 do
    <<sign::1, _::63>> = <<value::float>>
    {sign, 0, 0}
  end

  defp digits_of(value) do
    <<sign::1, _::63>> = <<value::float>>

    [mantissa | exponent] = value |> abs() |> :erlang.float_to_binary([:short]) |> String.split("e")
    [whole, fraction] = String.split(mantissa, ".")
    exponent = exponent |> List.first("0") |> String.to_integer()

    normalise(sign, String.to_integer(whole <> fraction), exponent - byte_size(fraction))
  end
end
