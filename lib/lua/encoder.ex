defprotocol Lua.Encoder do
  @moduledoc """
  Says what a struct looks like to Lua.

  `to_lua/1` turns a struct into a value that `Lua.encode!/2` accepts. It is
  used wherever a host value goes into the VM:

    * `Lua.encode!/2`, `Lua.encode_list!/2` and `Lua.set!/3`
    * the values returned by `deflua` functions and by functions set with
      `Lua.set!/3`
    * the `reason` of `{:error, reason}` from such a function
    * the arguments of `Lua.call_function/3` and `Lua.call_function!/3`

  The one way past it is `{:userdata, term}`, which keeps `term` as it is. A
  script cannot read or print what userdata holds.

  The protocol is consulted for structs only, at any depth: `[%User{}]` and
  `%{"owner" => %User{}}` use it too. Other values keep their fixed encoding,
  described in `Lua.encode!/2`.

  A struct without an implementation raises. There is deliberately no default
  that hands every field to a script.

  ## Deriving

  Name the fields Lua may see with `:only`, or the ones it may not with
  `:except`:

      defmodule User do
        @derive {Lua.Encoder, only: [:id, :name]}
        defstruct [:id, :name, :password_hash]
      end

      {user, lua} = Lua.encode!(lua, %User{id: 1, name: "Ada", password_hash: "..."})

  Lua sees a table with the keys `id` and `name`. One of the two options is
  required, and each field named must exist in the struct. Prefer `:only`,
  since a field added to the struct later stays hidden.

  ## Implementing

  Write an implementation to change the shape of a value:

      defimpl Lua.Encoder, for: Money do
        def to_lua(%Money{cents: cents, currency: currency}) do
          %{amount: cents / 100, currency: currency}
        end
      end

  `to_lua/1` returns any value that `Lua.encode!/2` accepts: `nil`, booleans,
  numbers, `:inf`, `:neg_inf`, `:nan`, strings and other atoms, maps and
  lists of such values, `{:userdata, term}`, or functions. It may also return
  a value which is already encoded, such as a table reference, on its own and
  not inside a map or list. It may return other structs, which are encoded in
  turn, up to a fixed depth.

  `to_lua/1` must have no side effects, and may run more than once for one
  value: a return which holds a function is encoded twice.

  `to_lua/1` does not receive the Lua state. A value which has to be built
  with the state can be encoded before it is returned.

  Functions returned here are encoded as callbacks, as in `Lua.encode!/2`.

  An exception raised here reaches the host, and a `throw` is turned into one.

  The `:max_table_elements` and `:max_string_bytes` limits and the instruction
  budget of `Lua.new/1` do not apply to what `to_lua/1` builds, and a deadline
  is checked only once it has returned. Bound the size of what you expose.

  ## Keys

  A map key must be a string, a number, a boolean or an atom. A key is not
  passed to this protocol: a struct, a tuple, a list or a map used as a key
  raises, as does any other term Lua has no value for.

  ## Built-in implementations

  `Date`, `Time`, `NaiveDateTime` and `DateTime` become their ISO 8601
  strings, for example `"2026-03-01"` and `"2026-03-01T12:30:00Z"`. Lua has
  no date type, and this is the one standard text form. A `DateTime` keeps its
  offset but not the name of its time zone.

  Other standard structs have none, because more than one table shape would be
  reasonable. Convert a `MapSet` or a `Range` yourself, with `MapSet.to_list/1`
  or `Enum.to_list/1` for instance.

  ## Getting values back

  This protocol only covers values going into the VM, and a table does not
  remember which struct it came from. To read one back, name the struct with
  `Lua.decode!/3`:

      user = Lua.decode!(lua, ref, into: User)
      users = Lua.decode!(lua, ref, into: [User])

  Arguments of a `deflua` function arrive encoded, so decode them in the body
  the same way. A script can set only the fields that `only:` or `except:`
  exposes: every other field comes back as the struct's default, whatever the
  table holds. See `Lua.Decoder` for the targets, for structs that do not derive
  this protocol, and for `from_lua/1`, which parses what `to_lua/1` wrote, such
  as a date string.
  """

  @doc """
  Returns the value to encode in place of `term`.
  """
  @spec to_lua(t()) :: term()
  def to_lua(term)
end

defimpl Lua.Encoder, for: Any do
  defmacro __deriving__(module, struct, options) do
    fields = fields!(module, struct, options)

    quote do
      defimpl Lua.Encoder, for: unquote(module) do
        def to_lua(struct), do: Map.take(struct, unquote(fields))

        # `Lua.decode!/3` lets a script set these fields and no others.
        @doc false
        def __fields__, do: unquote(fields)
      end
    end
  end

  # Only reached through `@derive`, or by calling this module directly: the
  # protocol does not fall back to it.
  def to_lua(term) do
    raise ArgumentError, "Lua.Encoder has no implementation for #{inspect(term)}"
  end

  defp fields!(module, struct, options) do
    known = Map.keys(struct) -- [:__struct__]

    case options do
      [only: only] when is_list(only) ->
        check_fields!(module, :only, only, known)

      [except: except] when is_list(except) ->
        known -- check_fields!(module, :except, except, known)

      _ ->
        raise ArgumentError,
              "deriving Lua.Encoder for #{inspect(module)} needs either :only or :except, " <>
                "for example `@derive {Lua.Encoder, only: [:name]}`"
    end
  end

  # A misspelled field under `:except` would otherwise be shown to Lua.
  defp check_fields!(module, option, fields, known) do
    case fields -- known do
      [] ->
        fields

      unknown ->
        raise ArgumentError,
              "deriving Lua.Encoder for #{inspect(module)}: #{inspect(option)} names " <>
                "#{inspect(unknown)}, which the struct does not have"
    end
  end
end

defimpl Lua.Encoder, for: Date do
  def to_lua(date), do: Date.to_iso8601(date)
end

defimpl Lua.Encoder, for: Time do
  def to_lua(time), do: Time.to_iso8601(time)
end

defimpl Lua.Encoder, for: NaiveDateTime do
  def to_lua(naive), do: NaiveDateTime.to_iso8601(naive)
end

defimpl Lua.Encoder, for: DateTime do
  def to_lua(datetime), do: DateTime.to_iso8601(datetime)
end
