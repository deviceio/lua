defmodule Lua.Chunk do
  @moduledoc """
  A pre-compiled [chunk](https://www.lua.org/pil/1.1.html) of Lua code
  that can be executed at a future point in time
  """

  @type t :: %__MODULE__{}

  # `format` says which form the prototype's bytecode is in: 2, or 3 when it
  # holds `load_table`, which an earlier release cannot run. A chunk that
  # releases before 1.2.0 compiled has no such key.
  # `:ast` is the syntax tree of a chunk written with `~LUA`, so that
  # `Lua.Fragment` can put it into a larger program.
  defstruct [:prototype, :ast, format: 2]
end

defimpl Inspect, for: Lua.Chunk do
  # A chunk written with `~LUA` keeps its syntax tree and is shown as Lua. One
  # parsed from a string only has its name and its lines.
  def inspect(chunk, _opts) do
    case Map.get(chunk, :ast) do
      nil ->
        %{source: source, lines: {_, last}} = chunk.prototype
        "#Lua.Chunk<#{Kernel.inspect(source)}, #{last} #{if last == 1, do: "line", else: "lines"}>"

      _ast ->
        "#Lua.Chunk<#{Lua.Fragment.Preview.describe(chunk, "statements")}>"
    end
  end
end
