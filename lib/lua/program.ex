defmodule Lua.Program do
  @moduledoc """
  A program assembled from fragments by `Lua.Fragment.compile/2`.

    * `:source` - the program's text
    * `:chunk` - that same text, compiled. `Lua.eval!/2` also takes the program
    * `:origins` - for lines of `:source`, the template they came from

  A runtime error names a line of `:source`. `origin/2` says which template, and
  which step, wrote that line.
  """

  @type origin :: %{label: term(), file: String.t() | nil, line: pos_integer()}

  @type t :: %__MODULE__{
          source: String.t(),
          chunk: Lua.Chunk.t(),
          origins: [{pos_integer(), origin()}],
          depth: pos_integer() | nil
        }

  # `:depth` is how deep the source's tree goes, which spares a state with
  # `:max_nesting_depth` from parsing the text of a shallow program again.
  defstruct [:source, :chunk, :depth, origins: []]

  @doc """
  Where line `line` of the program's source was written, or `nil`.

      iex> step = Lua.Fragment.parse!("local x = 1\\nerror('boom')", file: "steps.lua")
      iex> {:ok, program} = step |> Lua.Fragment.label("load") |> Lua.Fragment.compile()
      iex> Lua.Program.origin(program, 2)
      %{label: "load", file: "steps.lua", line: 2}
  """
  @spec origin(t(), pos_integer()) :: origin() | nil
  def origin(%__MODULE__{origins: origins}, line), do: find_origin(origins, line)

  # For a chunk, which keeps a program's origins without its text.
  @doc false
  @spec find_origin([{pos_integer(), origin()}], pos_integer()) :: origin() | nil
  def find_origin(origins, line) do
    Enum.reduce_while(origins, nil, fn
      {at, origin}, _ when at <= line -> {:cont, origin}
      _, found -> {:halt, found}
    end)
  end
end

defimpl Inspect, for: Lua.Program do
  def inspect(%{source: source, chunk: chunk}, _opts) do
    count = source |> String.split("\n", trim: true) |> length()
    lines = if count == 1, do: "line", else: "lines"

    "#Lua.Program<#{Kernel.inspect(chunk.prototype.source)}, #{count} #{lines}>"
  end
end
