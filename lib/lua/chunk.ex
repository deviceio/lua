defmodule Lua.Chunk do
  @moduledoc """
  A pre-compiled [chunk](https://www.lua.org/pil/1.1.html) of Lua code
  that can be executed at a future point in time

  A chunk can be saved and run by a later version of this library. A chunk in a
  format that the running version does not know, such as one saved by a later
  version, is refused with an `ArgumentError` before any of it runs. Compile it
  again from its source.
  """

  @type t :: %__MODULE__{}

  # `format` says which form the prototype's bytecode is in. A chunk that an
  # earlier release compiled has no such key.
  defstruct [:prototype, format: 2]
end
