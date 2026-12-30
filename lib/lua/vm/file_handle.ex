defmodule Lua.VM.FileHandle do
  @moduledoc false

  # The value of a file's userdata. What the file is and where it is at are in
  # the state, under the userdata's id, so this says only "I am a file".

  defstruct []
end
