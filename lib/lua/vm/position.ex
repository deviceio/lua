defmodule Lua.VM.Position do
  @moduledoc false

  # Where a VM error's Lua value says it happened.
  #
  # Lua 5.3 puts `source:line: ` in front of a string error value when the
  # error comes from a place in Lua code. Each VM exception carries that place
  # in `:position`, apart from the `:line` and `:source` that describe it to
  # the host:
  #
  #   * `{source, line}` - the value gets the prefix
  #   * `:caller` - raised by a native function, or by a helper that does not
  #     know the line: the Lua code that reaches it fills in its own line, and
  #     without one (a native called by another native) the value stays bare
  #   * `:operator` - raised by a table operation that both instructions and
  #     native functions use: only an instruction places it, as PUC-Lua gives
  #     no position to an operator that fails inside a C function
  #   * `nil` - the value stays bare

  @type t :: {binary(), pos_integer()} | :caller | :operator | nil

  @doc "The position for `line` of `source`, or `nil` when either is unknown."
  @spec at(term(), term()) :: t()
  def at(line, source) when is_integer(line) and line > 0 and is_binary(source), do: {source, line}
  def at(_line, _source), do: nil

  @doc """
  Places what a native function raised: the line calling it goes to an error
  waiting for one, and an operator that failed inside it gets none.
  """
  @spec place(Exception.t(), term(), term()) :: Exception.t()
  def place(%{position: :caller} = error, line, source), do: %{error | position: at(line, source) || :caller}
  def place(%{position: :operator} = error, _line, _source), do: %{error | position: nil}
  def place(error, _line, _source), do: error

  @doc "Places an error raised by the operation of the instruction at `line` of `source`."
  @spec operator(Exception.t(), term(), term()) :: Exception.t()
  def operator(%{position: waiting} = error, line, source) when waiting in [:operator, :caller] do
    case at(line, source) do
      nil -> error
      position -> %{error | position: position, line: line, source: source}
    end
  end

  def operator(error, _line, _source), do: error

  @doc "Leaves an error bare if it reached no Lua code on its way out of a native function."
  @spec bare(Exception.t()) :: Exception.t()
  def bare(%{position: waiting} = error) when waiting in [:caller, :operator], do: %{error | position: nil}
  def bare(error), do: error
end
