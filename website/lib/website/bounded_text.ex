defmodule Website.BoundedText do
  @moduledoc """
  Turns script values into text without ever building more than a set number
  of bytes.

  A script can hand a builtin hundreds of references to one large string.
  The references cost it almost nothing, but converting every value and then
  truncating the result would first allocate all of it at once, and a
  process heap limit does not stop an allocation that happens in one step.
  So each value is cut to what is left of the budget before it is joined, and
  no further values are converted once the budget is spent.
  """

  @doc """
  Joins `values`, converted with `to_text`, with `separator`, returning at
  most `max_bytes` bytes.

  The cut is by byte, so a multi-byte character may be split at the end. A
  caller that sees `max_bytes` bytes cannot tell whether anything was left
  out; ask for one byte more than the limit to detect that.
  """
  @spec join(Enumerable.t(), String.t(), non_neg_integer(), (term() -> binary())) :: binary()
  def join(values, separator, max_bytes, to_text) do
    {parts, _left} =
      values
      |> Stream.with_index()
      |> Enum.reduce_while({[], max_bytes}, fn
        _value, {_parts, 0} = acc ->
          {:halt, acc}

        {value, index}, {parts, left} ->
          between = if index == 0, do: "", else: take(separator, left)
          left = left - byte_size(between)
          text = take(to_text.(value), left)

          {:cont, {[parts, between, text], left - byte_size(text)}}
      end)

    IO.iodata_to_binary(parts)
  end

  @doc "At most the first `max_bytes` bytes of `binary`, without copying."
  @spec take(binary(), non_neg_integer()) :: binary()
  def take(binary, max_bytes) when byte_size(binary) <= max_bytes, do: binary
  def take(binary, max_bytes), do: binary_part(binary, 0, max_bytes)
end
