defmodule Lua.Chunk do
  @moduledoc """
  A pre-compiled [chunk](https://www.lua.org/pil/1.1.html) of Lua code
  that can be executed at a future point in time
  """

  @type t :: %__MODULE__{}

  # `format` says which form the prototype's bytecode is in. A chunk that an
  # earlier release compiled has no such key.
  # `:ast` is the syntax tree of a chunk written with `~LUA`, so that
  # `Lua.Fragment` can put it into a larger program.
  # `:origins` is kept for a program put together from templates: which template,
  # and which step, wrote each line of it.
  defstruct [:prototype, :ast, :origins, format: 2]
end
