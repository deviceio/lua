defmodule Lua.VM.Special do
  @moduledoc false
  # IEEE 754 arithmetic and ordering for the three float values the BEAM cannot
  # hold, written as the atoms `:inf`, `:neg_inf` and `:nan`.
  #
  # Every function here takes any Lua number, finite or not. Callers keep their
  # own guarded clause for ordinary numbers and only come here when an operand is
  # one of the atoms, or when the finite operation raised because its result does
  # not fit a float.
  #
  # Erlang term order puts atoms above all numbers and sorts the three atoms
  # alphabetically, so `<`, `>`, `<=` and `>=` must never see them.

  alias Lua.VM.Numeric

  defguard is_special(v) when v === :inf or v === :neg_inf or v === :nan
  defguard is_lua_number(v) when is_number(v) or is_special(v)

  @typep t :: number() | :inf | :neg_inf | :nan

  @doc "Whether the sign bit of a number is set, `-0.0` included."
  @spec negative?(number() | :inf | :neg_inf) :: boolean()
  def negative?(:inf), do: false
  def negative?(:neg_inf), do: true
  def negative?(n) when is_integer(n), do: n < 0
  def negative?(n) when is_float(n), do: match?(<<1::1, _::63>>, <<n::float>>)

  @doc "The infinity with the given sign."
  @spec inf(boolean()) :: :inf | :neg_inf
  def inf(true), do: :neg_inf
  def inf(false), do: :inf

  @doc "The zero with the given sign."
  # Computed rather than written as two literals: before OTP 27 the compiler
  # takes `0.0` and `-0.0` for the same constant and keeps only one of them.
  @spec zero(boolean()) :: float()
  def zero(negative), do: 0.0 * if(negative, do: -1.0, else: 1.0)

  defp signs_differ?(a, b), do: negative?(a) != negative?(b)

  @spec to_float(t()) :: float() | :inf | :neg_inf | :nan
  def to_float(n) when is_special(n), do: n
  def to_float(n), do: n * 1.0

  @spec neg(t()) :: t()
  def neg(:inf), do: :neg_inf
  def neg(:neg_inf), do: :inf
  def neg(:nan), do: :nan
  def neg(n), do: -n

  @spec add(t(), t()) :: t()
  def add(:nan, _), do: :nan
  def add(_, :nan), do: :nan
  def add(:inf, :neg_inf), do: :nan
  def add(:neg_inf, :inf), do: :nan
  def add(a, _) when is_special(a), do: a
  def add(_, b) when is_special(b), do: b

  def add(a, b) do
    a + b
  rescue
    # Only two operands of the same sign can overflow a sum.
    ArithmeticError -> inf(negative?(a))
  end

  @spec sub(t(), t()) :: t()
  def sub(a, b) when is_special(a) or is_special(b), do: add(a, neg(b))

  def sub(a, b) do
    a - b
  rescue
    ArithmeticError -> inf(negative?(a))
  end

  @spec mul(t(), t()) :: t()
  def mul(:nan, _), do: :nan
  def mul(_, :nan), do: :nan

  def mul(a, b) when is_special(a) or is_special(b) do
    # `==` so that `-0.0` counts as zero.
    if a == 0 or b == 0, do: :nan, else: inf(signs_differ?(a, b))
  end

  def mul(a, b) do
    a * b
  rescue
    ArithmeticError -> inf(signs_differ?(a, b))
  end

  @doc "Float division, the `/` operator."
  @spec div(t(), t()) :: t()
  def div(:nan, _), do: :nan
  def div(_, :nan), do: :nan
  def div(a, b) when is_special(a) and is_special(b), do: :nan
  def div(a, b) when is_special(a), do: inf(signs_differ?(a, b))
  def div(a, b) when is_special(b), do: zero(signs_differ?(a, b))

  def div(a, b) when b == 0 do
    if a == 0, do: :nan, else: inf(signs_differ?(a, b))
  end

  def div(a, b) do
    a / b
  rescue
    ArithmeticError -> inf(signs_differ?(a, b))
  end

  @doc "`floor(a / b)` as a float, the `//` operator when either operand is a float."
  @spec floor_div(t(), t()) :: t()
  def floor_div(a, b) do
    case __MODULE__.div(a, b) do
      q when is_float(q) -> Float.floor(q)
      q -> q
    end
  end

  @doc "The `%` operator when either operand is a float."
  @spec mod(t(), t()) :: t()
  def mod(a, b) when a === :nan or b === :nan or a === :inf or a === :neg_inf, do: :nan
  def mod(_, b) when b == 0, do: :nan

  # A finite `a` is its own remainder against an infinity, moved to the
  # divisor's side of zero.
  def mod(a, :inf), do: if(a < 0, do: :inf, else: to_float(a))
  def mod(a, :neg_inf), do: if(a > 0, do: :neg_inf, else: to_float(a))

  def mod(a, b) do
    a - Float.floor(a / b) * b
  rescue
    # At the edge of the float range the quotient or the product overflows
    # though the remainder itself fits. `fmod` cannot overflow.
    ArithmeticError ->
      remainder = :math.fmod(a, b)
      if remainder != 0 and remainder < 0 != b < 0, do: remainder + b, else: remainder
  end

  @doc "The `^` operator, following C `pow`."
  @spec pow(t(), t()) :: t()
  def pow(_, b) when b == 0, do: 1.0
  def pow(a, _) when a == 1, do: 1.0
  def pow(a, b) when a === :nan or b === :nan, do: :nan
  def pow(a, b) when b === :inf or b === :neg_inf, do: pow_inf_exponent(a, b === :inf)

  def pow(:inf, b), do: if(b > 0, do: :inf, else: 0.0)

  def pow(:neg_inf, b) do
    negative = odd_integer?(b)
    if b > 0, do: inf(negative), else: zero(negative)
  end

  def pow(a, b) when a == 0 and b < 0, do: inf(negative?(a) and odd_integer?(b))

  def pow(a, b) do
    :math.pow(a / 1, b / 1)
  rescue
    ArithmeticError ->
      cond do
        a > 0 -> :inf
        not integral?(b) -> :nan
        true -> inf(odd_integer?(b))
      end
  end

  defp pow_inf_exponent(a, positive) do
    cond do
      a == -1 -> 1.0
      a === :inf or a === :neg_inf or abs(a) > 1 -> if(positive, do: :inf, else: 0.0)
      true -> if(positive, do: 0.0, else: :inf)
    end
  end

  defp integral?(n) when is_integer(n), do: true
  defp integral?(n), do: Float.floor(n) == n

  # The exponent is a float in Lua, so an integer past 2^53 rounds before its
  # parity is read.
  defp odd_integer?(n) do
    f = n * 1.0
    integral?(f) and rem(trunc(f), 2) != 0
  end

  # ── Ordering ───────────────────────────────────────────────────────────────

  @doc "`a < b`. NaN is not ordered against anything."
  @spec lt(t(), t()) :: boolean()
  def lt(a, b) when is_number(a) and is_number(b), do: a < b
  def lt(a, b) when a === :nan or b === :nan, do: false
  def lt(a, b), do: a !== b and (a === :neg_inf or b === :inf)

  @doc "`a <= b`."
  @spec le(t(), t()) :: boolean()
  def le(a, b) when is_number(a) and is_number(b), do: a <= b
  def le(a, b) when a === :nan or b === :nan, do: false
  def le(a, b), do: a === b or lt(a, b)

  # ── Numeric `for` ──────────────────────────────────────────────────────────

  @doc "Whether a float loop runs its first iteration."
  # PUC-Lua tests for "already past the limit" here, so a NaN among the controls
  # still runs the body once.
  @spec for_start?(t(), t(), t()) :: boolean()
  def for_start?(init, limit, step) do
    if lt(0, step), do: not lt(limit, init), else: not lt(init, limit)
  end

  @doc "Whether a loop goes round again with the stepped `counter`."
  @spec for_continue?(t(), t(), t()) :: boolean()
  def for_continue?(counter, limit, step) do
    if lt(0, step), do: le(counter, limit), else: le(limit, counter)
  end

  @doc """
  The integer limit standing in for a non-finite one when the loop counts in
  integers. A loop that must not run gets a limit already behind `init`.
  """
  @spec for_int_limit(integer(), :inf | :neg_inf | :nan, integer()) :: integer()
  def for_int_limit(init, :inf, step), do: if(step > 0, do: Numeric.max_int(), else: init + 1)
  def for_int_limit(init, _, step), do: if(step > 0, do: init - 1, else: Numeric.min_int())
end
