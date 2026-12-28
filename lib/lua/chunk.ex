defmodule Lua.Chunk do
  @moduledoc """
  A pre-compiled [chunk](https://www.lua.org/pil/1.1.html) of Lua code
  that can be executed at a future point in time
  """

  @type t :: %__MODULE__{}

  # `format` says which form the prototype's bytecode is in. A chunk that an
  # earlier release compiled has no such key.
  defstruct [:prototype, format: 2]
end
