defmodule Lua.VM.FloatFormat do
  @moduledoc false

  # Float to text, the way C printf writes it. The digits come from
  # `:erlang.float_to_binary/2` with `:scientific`, which is the platform's
  # `"%.*e"`: correctly rounded from the exact binary value, ties to even.
  # (`:io_lib.format/2` and the `:decimals` option round differently.)

  # PUC-Lua's LUAI_NUMFFORMAT is "%.14g".
  @lua_digits 14

  # Below this an integral float has at most 14 digits, so "%.14g" writes all of
  # them and no exponent.
  @integral_limit 1.0e14

  @doc """
  A finite float as Lua's `tostring` writes it: `%.14g`, then `.0` when the
  result would read back as an integer.
  """
  @spec to_lua(float()) :: String.t()
  def to_lua(value) when value == trunc(value) and abs(value) < @integral_limit do
    # `:decimals` is exact for an integral value, and keeps the sign of -0.0.
    :erlang.float_to_binary(value, decimals: 1)
  end

  def to_lua(value) do
    # Most floats a script writes down have few digits: then the shortest form
    # that reads back is already what "%.14g" prints, and cheaper to get. It
    # fits when it is at most 15 bytes (so at most 14 digits), has no exponent,
    # and is not below 1.0e-4, where "%g" switches to one.
    short = :erlang.float_to_binary(value, [:short])

    if byte_size(short) <= 15 and abs(value) >= 1.0e-4 and :binary.match(short, "e") == :nomatch do
      short
    else
      to_lua_rounded(value)
    end
  end

  defp to_lua_rounded(value) do
    text = general(value, @lua_digits)

    # A finite `%g` result without a point or an exponent is all digits.
    case :binary.match(text, [".", "e"]) do
      :nomatch -> text <> ".0"
      _ -> text
    end
  end

  @doc """
  C printf `%.*g`. With `alternate?` (the `#` flag) trailing zeros and the
  decimal point are kept.
  """
  @spec general(float(), non_neg_integer(), boolean()) :: String.t()
  def general(value, precision, alternate? \\ false) do
    precision = max(precision, 1)
    scientific = :erlang.float_to_binary(value, scientific: precision - 1)
    [mantissa, exponent] = :binary.split(scientific, "e")

    case String.to_integer(exponent) do
      exp when exp < -4 or exp >= precision ->
        trim(mantissa, alternate?) <> "e" <> exponent

      exp ->
        trim(fixed(mantissa, exp), alternate?)
    end
  end

  @doc """
  C printf `%.*e`, with the `#` flag as `alternate?`.
  """
  @spec scientific(float(), non_neg_integer(), boolean()) :: String.t()
  def scientific(value, 0, true) do
    [mantissa, exponent] = :binary.split(:erlang.float_to_binary(value, scientific: 0), "e")
    mantissa <> ".e" <> exponent
  end

  def scientific(value, precision, _alternate?), do: :erlang.float_to_binary(value, scientific: precision)

  # Move the decimal point of a "d.ddd" mantissa `exp` places.
  defp fixed("-" <> mantissa, exp), do: "-" <> fixed(mantissa, exp)

  defp fixed(mantissa, exp) do
    digits =
      case mantissa do
        <<first, ?., rest::binary>> -> <<first, rest::binary>>
        single -> single
      end

    if exp < 0 do
      "0." <> :binary.copy("0", -exp - 1) <> digits
    else
      <<whole::binary-size(exp + 1), fraction::binary>> = digits
      whole <> "." <> fraction
    end
  end

  # `%g` drops trailing zeros and a bare point; `%#g` keeps both.
  defp trim(text, true) do
    if has_point?(text), do: text, else: text <> "."
  end

  defp trim(text, false) do
    if has_point?(text), do: trim_zeros(text, byte_size(text) - 1), else: text
  end

  defp has_point?(text), do: :binary.match(text, ".") != :nomatch

  defp trim_zeros(text, last) do
    case :binary.at(text, last) do
      ?0 -> trim_zeros(text, last - 1)
      ?. -> binary_part(text, 0, last)
      _ -> binary_part(text, 0, last + 1)
    end
  end
end
