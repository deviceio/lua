defmodule Website.ClientInput do
  @moduledoc """
  Bounds on what a browser sends, applied before a page keeps any of it.

  A page holds its assigns for as long as its socket is open, so a value is
  cut here first. The cut value is a copy: a slice would keep the whole of the
  original alive.
  """

  alias Website.BoundedText

  @max_source_bytes 20_000

  @doc "The largest script an editor or a shared link may hand to a page."
  def max_source_bytes, do: @max_source_bytes

  @doc "True when `source` is larger than a page keeps."
  @spec source_too_long?(binary()) :: boolean()
  def source_too_long?(source), do: byte_size(source) > @max_source_bytes

  @doc "What a page keeps of a submitted script."
  @spec source(term()) :: String.t()
  def source(value), do: text(value, @max_source_bytes)

  @doc """
  At most the first `max_bytes` bytes of `value`, ending on a whole character.
  A value that is not a string gives `""`.
  """
  @spec text(term(), non_neg_integer()) :: String.t()
  def text(value, max_bytes) when is_binary(value) do
    case :unicode.characters_to_binary(BoundedText.take(value, max_bytes)) do
      {_reason, valid, _rest} -> :binary.copy(valid)
      valid -> :binary.copy(valid)
    end
  end

  def text(_value, _max_bytes), do: ""
end
