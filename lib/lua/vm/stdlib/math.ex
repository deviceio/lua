defmodule Lua.VM.Stdlib.Math do
  @moduledoc """
  Lua 5.3 math standard library.

  Provides mathematical functions including trigonometry, logarithms,
  random number generation, and numeric utilities.

  ## Functions

  - `math.abs(x)` - Returns the absolute value of x
  - `math.acos(x)` - Returns the arc cosine of x (in radians)
  - `math.asin(x)` - Returns the arc sine of x (in radians)
  - `math.atan(y [, x])` - Returns the arc tangent of y/x (in radians)
  - `math.ceil(x)` - Returns the smallest integer >= x
  - `math.cos(x)` - Returns the cosine of x (in radians)
  - `math.exp(x)` - Returns e^x
  - `math.floor(x)` - Returns the largest integer <= x
  - `math.fmod(x, y)` - Returns the remainder of x/y rounded toward zero
  - `math.log(x [, base])` - Returns the logarithm of x in the given base (default e)
  - `math.max(x, ...)` - Returns the maximum value among arguments
  - `math.min(x, ...)` - Returns the minimum value among arguments
  - `math.pi` - The value of π
  - `math.random([m [, n]])` - Returns a pseudo-random number. The generator is
    part of the state, so the same state gives the same numbers (see `Lua.new/1`)
  - `math.randomseed(x)` - Sets the seed for the pseudo-random generator
  - `math.sin(x)` - Returns the sine of x (in radians)
  - `math.sqrt(x)` - Returns the square root of x
  - `math.tan(x)` - Returns the tangent of x (in radians)
  - `math.tointeger(x)` - Converts x to an integer, or nil if not possible
  - `math.type(x)` - Returns "integer", "float", or nil
  - `math.huge` - Infinity, the atom `:inf`
  - `math.maxinteger` - Maximum value for an integer
  - `math.mininteger` - Minimum value for an integer
  """

  @behaviour Lua.VM.Stdlib.Library

  import Bitwise
  import Lua.VM.Special, only: [is_special: 1, is_lua_number: 1]

  alias Lua.VM.ArgumentError
  alias Lua.VM.Limits
  alias Lua.VM.Numeric
  alias Lua.VM.Special
  alias Lua.VM.State
  alias Lua.VM.Stdlib.Args
  alias Lua.VM.Stdlib.Util
  alias Lua.VM.Value

  @max_int 9_223_372_036_854_775_807

  @impl true
  def lib_name, do: "math"

  @doc false
  def docs do
    [
      {"math.abs", "x", "Returns the absolute value of x.", []},
      {"math.acos", "x", "Returns the arc cosine of x, in radians.", []},
      {"math.asin", "x", "Returns the arc sine of x, in radians.", []},
      {"math.atan", "y [, x]", "Returns the arc tangent of y/x, in radians.", []},
      {"math.ceil", "x", "Returns the smallest integral value not less than x.", []},
      {"math.cos", "x", "Returns the cosine of x, given in radians.", []},
      {"math.deg", "x", "Converts x from radians to degrees.", []},
      {"math.exp", "x", "Returns e raised to the power x.", []},
      {"math.floor", "x", "Returns the largest integral value not greater than x.", []},
      {"math.fmod", "x, y", "Returns the remainder of x divided by y, with the quotient rounded towards zero.", []},
      {"math.huge", nil, "A float larger than any other number: infinity.", []},
      {"math.log", "x [, base]", "Returns the logarithm of x, natural unless base is given.", []},
      {"math.max", "x, ...", "Returns the largest argument.", []},
      {"math.maxinteger", nil, "The largest integer.", []},
      {"math.min", "x, ...", "Returns the smallest argument.", []},
      {"math.mininteger", nil, "The smallest integer.", []},
      {"math.modf", "x", "Returns the integral part of x and its fractional part.", []},
      {"math.pi", nil, "The value of pi.", []},
      {"math.rad", "x", "Converts x from degrees to radians.", []},
      {"math.random", ["", "m", "m, n"], "Returns a random float in [0,1), an integer in [1,m], or an integer in [m,n].",
       differs: "The generator is not PUC Lua's, so a seed gives another sequence."},
      {"math.randomseed", "x", "Seeds the random generator of this state.",
       differs: "The generator is not PUC Lua's, so a seed gives another sequence."},
      {"math.sin", "x", "Returns the sine of x, given in radians.", []},
      {"math.sqrt", "x", "Returns the square root of x.", []},
      {"math.tan", "x", "Returns the tangent of x, given in radians.", []},
      {"math.tointeger", "x", "Returns x as an integer if it has an exact integer value, or nil.", []},
      {"math.type", "x", ~s(Returns "integer", "float", or nil if x is not a number.), []},
      {"math.ult", "m, n", "Returns whether m is below n when both are compared as unsigned integers.", []}
    ]
  end

  @impl true
  def install(state) do
    math_table = %{
      "abs" => {:native_func, &math_abs/2},
      "acos" => {:native_func, &math_acos/2},
      "asin" => {:native_func, &math_asin/2},
      "atan" => {:native_func, &math_atan/2},
      "ceil" => {:native_func, &math_ceil/2},
      "cos" => {:native_func, &math_cos/2},
      "deg" => {:native_func, &math_deg/2},
      "exp" => {:native_func, &math_exp/2},
      "floor" => {:native_func, &math_floor/2},
      "fmod" => {:native_func, &math_fmod/2},
      "log" => {:native_func, &math_log/2},
      "max" => {:native_func, &math_max/2},
      "min" => {:native_func, &math_min/2},
      "modf" => {:native_func, &math_modf/2},
      "pi" => :math.pi(),
      "rad" => {:native_func, &math_rad/2},
      "random" => {:native_func, &math_random/2},
      "randomseed" => {:native_func, &math_randomseed/2},
      "sin" => {:native_func, &math_sin/2},
      "sqrt" => {:native_func, &math_sqrt/2},
      "tan" => {:native_func, &math_tan/2},
      "tointeger" => {:native_func, &math_tointeger/2},
      "type" => {:native_func, &math_type/2},
      "ult" => {:native_func, &math_ult/2},
      "huge" => :inf,
      "maxinteger" => 9_223_372_036_854_775_807,
      "mininteger" => -9_223_372_036_854_775_808
    }

    {tref, state} = State.alloc_table(state, math_table)
    State.set_global(state, "math", tref)
  end

  # math.abs(x). Integer arithmetic wraps modulo 2^64 (Lua 5.3 §3.4.2), so
  # `math.abs(math.mininteger)` is `math.mininteger` itself rather than a value
  # that escapes the signed 64-bit range.
  defp math_abs([x], state) when is_integer(x) do
    {[Numeric.to_signed_int64(abs(x))], state}
  end

  defp math_abs([x], state) when is_float(x) do
    {[abs(x)], state}
  end

  defp math_abs([x], state) when is_special(x) do
    {[if(x === :neg_inf, do: :inf, else: x)], state}
  end

  defp math_abs(args, state), do: math_abs([rounding_arg(args, 1, "math.abs")], state)

  # math.acos(x)
  defp math_acos([x], state) when is_lua_number(x) do
    {[acos(x)], state}
  end

  defp math_acos(args, state), do: math_acos([Args.number(args, 1, "math.acos")], state)

  # math.asin(x)
  defp math_asin([x], state) when is_lua_number(x) do
    {[asin(x)], state}
  end

  defp math_asin(args, state), do: math_asin([Args.number(args, 1, "math.asin")], state)

  # math.atan(y [, x])
  defp math_atan([y], state) when is_number(y) do
    {[:math.atan(y / 1)], state}
  end

  defp math_atan([y], state) when is_special(y) do
    {[atan(y, 1)], state}
  end

  defp math_atan([y, x], state) when is_number(y) and is_number(x) do
    {[:math.atan2(y / 1, x / 1)], state}
  end

  defp math_atan([y, x], state) when is_lua_number(y) and is_lua_number(x) do
    {[atan(y, x)], state}
  end

  defp math_atan(args, state) do
    y = Args.number(args, 1, "math.atan")

    case Args.opt_number(args, 2, "math.atan", nil) do
      nil -> math_atan([y], state)
      x -> math_atan([y, x], state)
    end
  end

  # math.ceil(x). An integer argument is already integral and is returned
  # unchanged; routing it through a float would lose precision near the 64-bit
  # limits (e.g. `maxint` rounds up to 2^63 as a float).
  defp math_ceil([x], state) when is_integer(x) or is_special(x) do
    {[x], state}
  end

  defp math_ceil([x], state) when is_float(x) do
    {[integral_float_result(Float.ceil(x))], state}
  end

  defp math_ceil(args, state), do: math_ceil([rounding_arg(args, 1, "math.ceil")], state)

  # math.cos(x)
  defp math_cos([x], state) when is_number(x) do
    {[:math.cos(x / 1)], state}
  end

  defp math_cos([x], state) when is_special(x) do
    {[:nan], state}
  end

  defp math_cos(args, state), do: math_cos([Args.number(args, 1, "math.cos")], state)

  # math.deg(x) — radians to degrees
  defp math_deg([x], state) when is_lua_number(x) do
    {[Special.mul(x, 180.0 / :math.pi())], state}
  end

  defp math_deg(args, state), do: math_deg([Args.number(args, 1, "math.deg")], state)

  # math.rad(x) — degrees to radians
  defp math_rad([x], state) when is_lua_number(x) do
    {[Special.mul(x, :math.pi() / 180.0)], state}
  end

  defp math_rad(args, state), do: math_rad([Args.number(args, 1, "math.rad")], state)

  # math.exp(x)
  defp math_exp([x], state) when is_lua_number(x) do
    {[exp(x)], state}
  end

  defp math_exp(args, state), do: math_exp([Args.number(args, 1, "math.exp")], state)

  # math.floor(x). An integer argument is already integral and is returned
  # unchanged; routing it through a float would lose precision near the 64-bit
  # limits (e.g. `maxint` rounds up to 2^63 as a float).
  defp math_floor([x], state) when is_integer(x) or is_special(x) do
    {[x], state}
  end

  defp math_floor([x], state) when is_float(x) do
    {[integral_float_result(Float.floor(x))], state}
  end

  defp math_floor(args, state), do: math_floor([rounding_arg(args, 1, "math.floor")], state)

  # Lua 5.3 §6.7: `math.floor`/`math.ceil` return an integer when the integral
  # result fits the signed 64-bit range, otherwise the (already integral) float.
  # For a function whose result depends on whether it was given an integer or a
  # float: a numeric string is not an integer to it, so it is read as a float
  # (PUC-Lua's `lua_isinteger` then `luaL_checknumber`).
  defp rounding_arg(args, n, function_name) do
    number = Args.number(args, n, function_name)

    if is_binary(Enum.at(args, n - 1)) and is_integer(number), do: number / 1, else: number
  end

  defp integral_float_result(f) do
    truncated = trunc(f)
    if Numeric.signed?(truncated), do: truncated, else: f
  end

  # math.fmod(x, y)
  #
  # Returns the remainder of the division of x by y that rounds the quotient
  # toward zero (truncated division). Per Lua 5.3 §6.7:
  #
  #   * If both x and y are integers, the result is an integer.
  #   * Otherwise the result is a float, as C's fmod gives it (see
  #     `float_fmod/2`).
  #   * For two integers, y == 0 raises "bad argument #2 ... (zero)".
  #   * The integer case y == -1 short-circuits to 0 to avoid overflow on
  #     `mininteger / -1` (matching the C implementation in lmathlib.c).
  #
  # A float remainder by zero, or of an infinity, is NaN (the atom `:nan`).
  defp math_fmod([x, y], _state) when is_integer(x) and is_integer(y) and y == 0 do
    raise ArgumentError,
      function_name: "math.fmod",
      arg_num: 2,
      details: "zero"
  end

  defp math_fmod([x, y], state) when is_integer(x) and is_integer(y) and y == -1 do
    # Avoid overflow trap on mininteger / -1; remainder is always 0.
    {[0], state}
  end

  defp math_fmod([x, y], state) when is_integer(x) and is_integer(y) do
    {[Kernel.rem(x, y)], state}
  end

  defp math_fmod([x, y], state) when is_lua_number(x) and is_lua_number(y) do
    {[float_fmod(x, y)], state}
  end

  # Only two integers take the integer branch; a numeric string is a float.
  defp math_fmod(args, state) do
    x = rounding_arg(args, 1, "math.fmod")
    y = rounding_arg(args, 2, "math.fmod")

    case args do
      [a, b | _] when is_integer(a) and is_integer(b) -> math_fmod([a, b], state)
      _ -> {[float_fmod(x, y)], state}
    end
  end

  # math.log(x [, base])
  defp math_log([x], state) when is_lua_number(x) do
    {[ln(x)], state}
  end

  defp math_log([x, base], state) when is_lua_number(x) and is_lua_number(base) do
    {[Special.div(ln(x), ln(base))], state}
  end

  defp math_log(args, state) do
    x = Args.number(args, 1, "math.log")

    case Args.opt_number(args, 2, "math.log", nil) do
      nil -> math_log([x], state)
      base -> math_log([x, base], state)
    end
  end

  # math.max(x, ...)
  defp math_max([_ | _] = args, state) do
    state = Limits.charge_elements!(state, args)

    cond do
      Enum.all?(args, &is_number/1) or Enum.all?(args, &is_binary/1) ->
        {[Enum.max(args)], state}

      Enum.all?(args, &is_lua_number/1) ->
        {[Enum.reduce(args, fn x, best -> if Special.lt(best, x), do: x, else: best end)], state}

      true ->
        non_number = Enum.find(args, &(not is_lua_number(&1)))
        idx = Enum.find_index(args, &(&1 == non_number)) + 1

        raise ArgumentError,
          function_name: "math.max",
          arg_num: idx,
          expected: "number",
          got: Util.typeof(non_number)
    end
  end

  defp math_max([], _state) do
    raise ArgumentError.value_expected("math.max", 1)
  end

  # math.min(x, ...)
  defp math_min([_ | _] = args, state) do
    state = Limits.charge_elements!(state, args)

    cond do
      Enum.all?(args, &is_number/1) or Enum.all?(args, &is_binary/1) ->
        {[Enum.min(args)], state}

      Enum.all?(args, &is_lua_number/1) ->
        {[Enum.reduce(args, fn x, best -> if Special.lt(x, best), do: x, else: best end)], state}

      true ->
        non_number = Enum.find(args, &(not is_lua_number(&1)))
        idx = Enum.find_index(args, &(&1 == non_number)) + 1

        raise ArgumentError,
          function_name: "math.min",
          arg_num: idx,
          expected: "number",
          got: Util.typeof(non_number)
    end
  end

  defp math_min([], _state) do
    raise ArgumentError.value_expected("math.min", 1)
  end

  # math.random([m [, n]])
  defp math_random([], state) do
    {float, rand_state} = :rand.uniform_s(generator(state))
    {[float], %{state | cold: %{state.cold | rand_state: rand_state}}}
  end

  defp math_random([m], state) when is_integer(m) and m > 0 do
    {integer, rand_state} = :rand.uniform_s(m, generator(state))
    {[integer], %{state | cold: %{state.cold | rand_state: rand_state}}}
  end

  defp math_random([m, n], _state) when is_integer(m) and is_integer(n) and m <= n and n - m > @max_int do
    raise ArgumentError,
      function_name: "math.random",
      details: "interval too large"
  end

  defp math_random([m, n], state) when is_integer(m) and is_integer(n) and m <= n do
    {offset, rand_state} = :rand.uniform_s(n - m + 1, generator(state))
    {[m + offset - 1], %{state | cold: %{state.cold | rand_state: rand_state}}}
  end

  defp math_random(args, _state)
       when (length(args) == 1 and is_integer(hd(args))) or
              (length(args) == 2 and is_integer(hd(args)) and is_integer(hd(tl(args)))) do
    raise ArgumentError,
      function_name: "math.random",
      details: "interval is empty"
  end

  defp math_random([_] = args, state), do: math_random([Args.integer(args, 1, "math.random")], state)

  defp math_random([_, _] = args, state) do
    math_random([Args.integer(args, 1, "math.random"), Args.integer(args, 2, "math.random")], state)
  end

  defp math_random(_args, _state), do: raise(ArgumentError.wrong_number_of_arguments("random"))

  # math.randomseed(x [, y])
  defp math_randomseed([x], state) when is_integer(x) do
    {[], seed_generator(state, {x, 0, 0})}
  end

  defp math_randomseed([x, y], state) when is_integer(x) and is_integer(y) do
    {[], seed_generator(state, {x, y, 0})}
  end

  defp math_randomseed(args, state) do
    x = Args.integer(args, 1, "math.randomseed")

    case Args.opt_integer(args, 2, "math.randomseed", nil) do
      nil -> math_randomseed([x], state)
      y -> math_randomseed([x, y], state)
    end
  end

  defp seed_generator(state, seed), do: %{state | cold: %{state.cold | rand_state: :rand.seed_s(:exsss, seed)}}

  defp generator(%State{cold: %{rand_state: nil}}), do: :rand.seed_s(:exsss, unpredictable_seed())
  defp generator(%State{cold: %{rand_state: rand_state}}), do: rand_state

  defp unpredictable_seed do
    <<a::64, b::64, c::64>> = :crypto.strong_rand_bytes(24)
    {a, b, c}
  end

  # math.sin(x)
  defp math_sin([x], state) when is_number(x) do
    {[:math.sin(x / 1)], state}
  end

  defp math_sin([x], state) when is_special(x) do
    {[:nan], state}
  end

  defp math_sin(args, state), do: math_sin([Args.number(args, 1, "math.sin")], state)

  # math.sqrt(x)
  defp math_sqrt([x], state) when is_lua_number(x) do
    {[sqrt(x)], state}
  end

  defp math_sqrt(args, state), do: math_sqrt([Args.number(args, 1, "math.sqrt")], state)

  # math.tan(x)
  defp math_tan([x], state) when is_number(x) do
    {[:math.tan(x / 1)], state}
  end

  defp math_tan([x], state) when is_special(x) do
    {[:nan], state}
  end

  defp math_tan(args, state), do: math_tan([Args.number(args, 1, "math.tan")], state)

  # math.tointeger(x). Returns x as an integer when it has an exact integer
  # value within the signed 64-bit range, otherwise nil. Strings are coerced
  # via the standard numeric-string rules (Lua 5.3 `lua_tointegerx`).
  defp math_tointeger([x | _], state) when is_integer(x) do
    {[x], state}
  end

  defp math_tointeger([x | _], state) when is_float(x) do
    {[float_to_integer_or_nil(x)], state}
  end

  defp math_tointeger([x | _], state) when is_binary(x) do
    state = Limits.charge!(state, byte_size(x))

    case Value.parse_number(x) do
      n when is_integer(n) -> {[n], state}
      n when is_float(n) -> {[float_to_integer_or_nil(n)], state}
      _ -> {[nil], state}
    end
  end

  defp math_tointeger([_x | _], state) do
    {[nil], state}
  end

  defp math_tointeger([], _state) do
    raise ArgumentError.value_expected("math.tointeger", 1)
  end

  # A float converts to an integer only when it is integral and fits the signed
  # 64-bit range.
  defp float_to_integer_or_nil(f) do
    if Float.floor(f) == f do
      truncated = trunc(f)
      if Numeric.signed?(truncated), do: truncated
    end
  end

  # math.type(x)
  defp math_type([x | _], state) when is_integer(x) do
    {["integer"], state}
  end

  defp math_type([x | _], state) when is_float(x) do
    {["float"], state}
  end

  defp math_type([x | _], state) when is_special(x) do
    {["float"], state}
  end

  defp math_type([_x | _], state) do
    {[nil], state}
  end

  defp math_type([], _state) do
    raise ArgumentError.value_expected("math.type", 1)
  end

  # math.modf(x) — returns the integer and fractional parts of x.
  # Per Lua 5.3 §6.7: integer input returns itself plus 0.0 (float);
  # float input returns floor/ceil-toward-zero as a float plus the
  # fractional remainder.
  defp math_modf([:nan | _], state), do: {[:nan, :nan], state}

  defp math_modf([x | _], state) when is_special(x), do: {[x, 0.0], state}

  defp math_modf([x | _], state) when is_integer(x) do
    {[x, 0.0], state}
  end

  defp math_modf([x | _], state) when is_float(x) do
    cond do
      x == 0.0 ->
        {[x, x], state}

      x > 0.0 ->
        i = Float.floor(x)
        {[i, x - i], state}

      true ->
        i = Float.ceil(x)
        {[i, x - i], state}
    end
  end

  defp math_modf(args, state), do: math_modf([rounding_arg(args, 1, "math.modf")], state)

  # math.ult(a, b) — unsigned 64-bit comparison of two integers.
  defp math_ult([a, b | _], state) when is_integer(a) and is_integer(b) do
    mask = 0xFFFFFFFFFFFFFFFF
    ua = a &&& mask
    ub = b &&& mask
    {[ua < ub], state}
  end

  defp math_ult(args, state) do
    math_ult([Args.integer(args, 1, "math.ult"), Args.integer(args, 2, "math.ult")], state)
  end

  # ── Functions defined on every float, infinities and NaN included ──────────

  # Out of the domain, C's `acos` and `asin` give NaN.
  defp acos(x) when is_number(x) and x >= -1 and x <= 1, do: :math.acos(x / 1)
  defp acos(_), do: :nan

  defp asin(x) when is_number(x) and x >= -1 and x <= 1, do: :math.asin(x / 1)
  defp asin(_), do: :nan

  # `atan2` with at least one special operand, where an infinity counts as a
  # unit step along its axis.
  defp atan(y, x) when y === :nan or x === :nan, do: :nan

  defp atan(y, x) when is_special(y) and is_special(x), do: :math.atan2(unit(y), unit(x))
  defp atan(y, x) when is_special(y), do: :math.atan2(unit(y), 0.0 * x)

  # A finite `y` against an infinity is a zero with the sign of `y`.
  defp atan(y, x), do: :math.atan2(Special.zero(Special.negative?(y)), unit(x))

  defp unit(:inf), do: 1.0
  defp unit(:neg_inf), do: -1.0

  defp exp(x) when is_number(x) do
    :math.exp(x / 1)
  rescue
    ArithmeticError -> :inf
  end

  defp exp(:neg_inf), do: 0.0
  defp exp(x), do: x

  defp sqrt(:inf), do: :inf
  defp sqrt(x) when is_number(x) and x >= 0, do: :math.sqrt(x / 1)
  defp sqrt(_), do: :nan

  defp ln(x) when is_number(x) and x > 0, do: :math.log(x / 1)
  defp ln(:inf), do: :inf
  defp ln(x) when is_special(x), do: :nan
  defp ln(x) when x == 0, do: :neg_inf
  defp ln(_), do: :nan

  # C `fmod`: the remainder keeps the sign of the dividend.
  defp float_fmod(x, y) when is_number(x) and is_number(y) and y != 0, do: :math.fmod(x / 1, y / 1)
  defp float_fmod(x, y) when x === :nan or y === :nan or x === :inf or x === :neg_inf, do: :nan
  defp float_fmod(x, y) when is_special(y), do: x * 1.0
  defp float_fmod(_x, _zero), do: :nan
end
