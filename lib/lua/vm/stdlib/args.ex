defmodule Lua.VM.Stdlib.Args do
  @moduledoc false

  # How a library function reads an argument (PUC-Lua's `luaL_check*` and
  # `luaL_opt*`): a number is accepted where a string is expected, as the text
  # `tostring` writes, a numeric string where a number is expected, and a float
  # with an integral value where an integer is expected.
  #
  # `n` is the 1-based position of the argument. Functions match the usual
  # types in their own heads and call these only for what is left, so a
  # well-typed call pays nothing.

  import Lua.VM.Special, only: [is_lua_number: 1, is_special: 1]

  alias Lua.VM.ArgumentError
  alias Lua.VM.Numeric
  alias Lua.VM.Stdlib.Util
  alias Lua.VM.Value

  require Lua.VM.Special

  # Stands for an argument the caller did not pass. No Lua value is this atom.
  @absent :no_value

  def string(args, n, function_name), do: string!(fetch(args, n), n, function_name)
  def number(args, n, function_name), do: number!(fetch(args, n), n, function_name)
  def integer(args, n, function_name), do: integer!(fetch(args, n), n, function_name)

  # The `opt_*` readers take an argument that may be left out or nil, in which
  # case it is `default`.
  def opt_string(args, n, function_name, default) do
    case fetch(args, n) do
      value when value == @absent or value == nil -> default
      value -> string!(value, n, function_name)
    end
  end

  def opt_number(args, n, function_name, default) do
    case fetch(args, n) do
      value when value == @absent or value == nil -> default
      value -> number!(value, n, function_name)
    end
  end

  def opt_integer(args, n, function_name, default) do
    case fetch(args, n) do
      value when value == @absent or value == nil -> default
      value -> integer!(value, n, function_name)
    end
  end

  def string!(value, _n, _function_name) when is_binary(value), do: value
  def string!(value, _n, _function_name) when is_lua_number(value), do: Value.to_string(value)
  def string!(value, n, function_name), do: type_error!(value, n, function_name, "string")

  def number!(value, _n, _function_name) when is_lua_number(value), do: value

  def number!(value, n, function_name) when is_binary(value) do
    case Value.parse_number(value) do
      nil -> type_error!(value, n, function_name, "number")
      number -> number
    end
  end

  def number!(value, n, function_name), do: type_error!(value, n, function_name, "number")

  def integer!(value, _n, _function_name) when is_integer(value), do: value

  def integer!(value, n, function_name) do
    case number!(value, n, function_name) do
      integer when is_integer(integer) -> integer
      float when is_float(float) -> float_to_integer!(float, n, function_name)
      special when is_special(special) -> no_integer_representation!(n, function_name)
    end
  end

  @doc "Raises PUC-Lua's `bad argument #n to 'f' (expected expected, got type)`."
  @spec type_error!(term(), pos_integer(), String.t(), String.t()) :: no_return()
  def type_error!(value, n, function_name, expected) do
    got = if value == @absent, do: "no value", else: Util.typeof(value)

    raise ArgumentError, function_name: function_name, arg_num: n, expected: expected, got: got
  end

  defp float_to_integer!(float, n, function_name) do
    if float == Float.floor(float) and Numeric.signed?(trunc(float)) do
      trunc(float)
    else
      no_integer_representation!(n, function_name)
    end
  end

  defp no_integer_representation!(n, function_name) do
    raise ArgumentError, function_name: function_name, arg_num: n, details: "number has no integer representation"
  end

  defp fetch([value | _], 1), do: value
  defp fetch([_ | rest], n), do: fetch(rest, n - 1)
  defp fetch([], _n), do: @absent
end
