defmodule Lua.VM.Display.Table do
  @moduledoc """
  Display wrapper for a Lua table reference returned across the
  `Lua.eval!/2` boundary in `decode: false` mode.

  Carries a snapshot of the table's contents (`:peek`) so the
  `Inspect` impl does not need access to live VM state. The wrap is
  a display affordance only — internally the VM still uses the
  `{:tref, id}` tuple, and pattern-matches against that tag remain
  the supported way to detect a table reference.

  ## Fields

  - `:id` — the integer id of the underlying `{:tref, id}` reference.
  - `:peek` — a snapshot of the table's data as it was at the time
    the eval boundary was crossed, suitable for human display. May
    be a list (sequence-like tables) or a map (mixed-key tables).
    Truncated to `Inspect.Opts.limit` entries when rendered. When a
    table (transitively) contains itself — e.g. the `T.__index = T`
    OOP idiom — the recurring occurrence carries `:circular` instead
    of a snapshot, bounding an otherwise infinite walk. A table on a
    cycle is snapshotted once, with the `:circular` marks of the path
    that reached it first, and that snapshot is reused wherever it
    appears again, so a later path can show a `:circular` table that
    is not open on that path. Tables past
    the `:max_decode_nodes` option of `Lua.new/1` carry `:truncated`.
  - `:ref` — the original `{:tref, id}` tuple so callers can
    round-trip the value back into the VM (via `Lua.set!/3`,
    `Lua.encode!/2`, etc.).

  See `Lua.eval!/3` and the `decode:` option.
  """

  alias Lua.VM.Display.Table

  @type t :: %__MODULE__{
          id: non_neg_integer(),
          peek: list() | map() | :circular | :truncated,
          ref: tuple()
        }

  defstruct [:id, :peek, :ref]

  defimpl Inspect do
    import Inspect.Algebra

    def inspect(%Table{id: id, peek: marker}, _opts) when marker in [:circular, :truncated] do
      concat([
        "#Lua.Table<id: ",
        Integer.to_string(id),
        ", ",
        Atom.to_string(marker),
        ">"
      ])
    end

    def inspect(%Table{id: id, peek: peek}, opts) do
      concat([
        "#Lua.Table<id: ",
        Integer.to_string(id),
        ", ",
        to_doc(peek, opts),
        ">"
      ])
    end
  end
end
