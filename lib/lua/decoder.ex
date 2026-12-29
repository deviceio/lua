defmodule Lua.Decoder do
  @moduledoc """
  Turns what a script hands back into the Elixir data the host names.

  The host names the target, with the `:into` option of `Lua.decode!/3` or with
  `cast!/2`. Nothing in a table picks a type: a script cannot choose a module,
  and no script string is turned into an atom.

      defmodule User do
        @derive {Lua.Encoder, only: [:id, :name]}
        defstruct [:id, :name, role: "member"]
      end

      user = Lua.decode!(lua, ref, into: User)

  ## Which fields a script can set

  A struct accepts exactly the fields its `Lua.Encoder` derive exposes, so with
  `only: [:id, :name]` a table that carries `role = "admin"` leaves `role` at
  `"member"`. A struct that does not derive it needs `into: {User, only: [:id,
  :name]}` or `from_lua/1`, and nothing is guessed, because all of its fields
  would include the ones, such as `role = "admin"`, that a script must not set.

  ## Targets

    * A struct module that derives `Lua.Encoder`. The names of the exposed
      fields are looked up in the table, as strings. Other keys are dropped. A
      field that is not exposed, or that the table does not have, keeps the
      struct's default. A missing `@enforce_keys` field raises, so a struct with
      an enforced key that is not exposed needs `from_lua/1`. A sequence such as
      `{1, 2}` has no named fields and raises. Field values are not checked:
      each is whatever the script wrote. Validate with `from_lua/1` when that
      matters.
    * `{module, only: fields}` - the same, with the fields named here. It works
      for any struct without `from_lua/1`, and replaces what a derive exposes.
    * A module that defines `from_lua/1`, struct or not. See
      [Taking over with from_lua/1](#module-taking-over-with-from_lua-1).
    * `:map` - a map with every key of the table. A sequence becomes a map from
      `1` to `n`.
    * `:list` - a list in index order. The table's keys have to be exactly `1`
      to `n`. A hole, a string key or a key below `1` raises.
    * `[target]` - a list, as `:list`, with each element read as `target`.

  The empty table is `[]` for a list target, `%{}` for `:map`, and a struct of
  defaults for a struct.

  Every failure raises `Lua.RuntimeException`, which names the target and the
  reason. An `:into` value that is none of the targets above raises
  `ArgumentError`. So does a struct whose fields are not named by a derive or
  by `only:`, and `only:` naming a module that has `from_lua/1` or a field the
  struct does not have.

  ## Field values

  Below the top level, values are what `Lua.Table.deep_cast/1` gives: a
  sequence is a list, any other table is a map with string or number keys, and
  numbers, strings and booleans are themselves.

  Lua does not say whether an empty table is a list or a map. It is `%{}`, except
  in a struct field whose default is a list, where it is `[]`.

  Some things do not survive the trip through Lua:

    * A field set to `nil` is absent from the table, so it comes back as the
      struct's default, which need not be `nil`. An `@enforce_keys` field set to
      `nil` is missing from the table too, and raises.
    * A field the script never saw, such as one left out with `only:` when
      deriving `Lua.Encoder`, also comes back as the default. It is not restored.
    * Atoms other than booleans, `:inf`, `:neg_inf` and `:nan` come back as
      strings.
    * A map with the keys `1` to `n` comes back as a list.

  A table that contains itself is left as a `{:tref, id}` where it repeats, as
  `Lua.decode!/2` leaves it.

  ## Taking over with from_lua/1

  Define `from_lua/1` to parse or validate. It is used in place of the field by
  field reading, so `@enforce_keys`, defaults and which fields a script can set
  are then up to it.

  It receives the whole value as described under
  [Field values](#module-field-values): usually a map with string keys, a list
  for a sequence, `%{}` for the empty table, or the value itself when the script
  did not return a table. It returns `{:ok, value}` or `{:error, reason}`.
  Anything else raises, so that a failure is never mistaken for a result.

      defmodule Event do
        @behaviour Lua.Decoder

        defstruct [:name, :on]

        @impl Lua.Decoder
        def from_lua(%{"name" => name, "on" => on}) when is_binary(on) do
          with {:ok, date} <- Date.from_iso8601(on) do
            {:ok, %__MODULE__{name: name, on: date}}
          end
        end

        def from_lua(_), do: {:error, "expected a name and a date"}
      end

  ## Nested structs

  A struct read field by field holds plain maps and lists. To have a field be a
  struct, or a list of structs, define `from_lua/1` on the parent and call
  `cast!/2` on those fields. Here `User` is the struct above.

      defmodule Team do
        @behaviour Lua.Decoder

        defstruct [:owner, members: []]

        @impl Lua.Decoder
        def from_lua(%{"owner" => owner} = team) do
          {:ok,
           %__MODULE__{
             owner: Lua.Decoder.cast!(owner, User),
             members: Lua.Decoder.cast!(Map.get(team, "members", %{}), [User])
           }}
        end

        def from_lua(_), do: {:error, "a team needs an owner"}
      end

  Inside `from_lua/1`, do not call `cast!/2` with the module itself: that calls
  `from_lua/1` again. Build the struct directly.
  """

  alias Lua.Table

  @typedoc "What to read a decoded value as."
  @type target :: module() | {module(), [only: [atom()]]} | :map | :list | [target()]

  @doc """
  Reads a value as the module that defines it. See
  [Taking over with from_lua/1](#module-taking-over-with-from_lua-1).
  """
  @callback from_lua(value :: term()) :: {:ok, term()} | {:error, term()}

  @doc """
  Reads already decoded data as `target`.

  `data` is what `Lua.decode!/2` or `Lua.eval!/2` returns for a value, or what
  `from_lua/1` receives. No Lua state is needed. For a table reference, use
  `Lua.decode!/3`.

      iex> {[result], _lua} = Lua.eval!("return {10, 20}")
      iex> result
      [{1, 10}, {2, 20}]
      iex> Lua.Decoder.cast!(result, :list)
      [10, 20]
      iex> Lua.Decoder.cast!(result, :map)
      %{1 => 10, 2 => 20}

      iex> {[result], _lua} = Lua.eval!("return {first = 1, last = 9, step = 2}")
      iex> Lua.Decoder.cast!(result, {Range, only: [:first, :last, :step]})
      1..9//2
  """
  @spec cast!(term(), target()) :: term()
  def cast!(data, target), do: run!(normalize(data), resolve!(target))

  # The `:into` half of `Lua.decode!/3`. A bad target is reported before the
  # value is looked at.
  @doc false
  def decode!(lua, value, target) do
    plan = resolve!(target)

    lua |> Lua.decode!(value) |> normalize() |> run!(plan)
  end

  defp run!(data, plan) do
    case build(data, plan) do
      {:ok, value} -> value
      {:error, reason} -> fail!(plan, reason)
    end
  end

  # Checks the target once, so that a list of structs does not ask about its
  # module for every element.
  defp resolve!(:map), do: :map
  defp resolve!(:list), do: :list
  defp resolve!([target]), do: {:list, resolve!(target)}

  defp resolve!({module, [only: only]} = target) when is_atom(module) and is_list(only) do
    cond do
      from_lua?(module) ->
        raise ArgumentError,
              "cannot decode into #{inspect(target)}: #{inspect(module)} has from_lua/1, " <>
                "which decides the fields itself, so only: would be ignored"

      struct?(module) ->
        known = fields(module)

        case only -- Enum.map(known, &elem(&1, 0)) do
          [] ->
            {:struct, module, Enum.filter(known, fn {field, _, _} -> field in only end)}

          unknown ->
            raise ArgumentError,
                  "cannot decode into #{inspect(target)}: only: names #{inspect(unknown)}, " <>
                    "which the struct does not have"
        end

      true ->
        bad_target!(target)
    end
  end

  defp resolve!(module) when is_atom(module) do
    cond do
      from_lua?(module) -> {:from_lua, module}
      struct?(module) -> {:struct, module, exposed_fields!(module)}
      true -> bad_target!(module)
    end
  end

  defp resolve!(other), do: bad_target!(other)

  defp from_lua?(module), do: Code.ensure_loaded?(module) and function_exported?(module, :from_lua, 1)

  defp struct?(module), do: Code.ensure_loaded?(module) and function_exported?(module, :__struct__, 0)

  # The fields the struct's `Lua.Encoder` derive shows a script are the ones a
  # script may set. A hand-written implementation does not say which those are.
  defp exposed_fields!(module) do
    impl = Lua.Encoder.impl_for(module.__struct__())

    if impl && Code.ensure_loaded?(impl) && function_exported?(impl, :__fields__, 0) do
      # Not `impl.__fields__()`: the compiler warns about each implementation without one.
      exposed = apply(impl, :__fields__, [])

      Enum.filter(fields(module), fn {field, _, _} -> field in exposed end)
    else
      raise ArgumentError,
            "cannot decode into #{inspect(module)}: a script could set any of its fields. Derive " <>
              "Lua.Encoder with only: or except:, pass into: {#{inspect(module)}, only: [...]}, " <>
              "or define from_lua/1"
    end
  end

  # Each field with the string it is looked up as and its default, worked out
  # once per call. `__exception__` marks a struct, it is not one of its fields.
  defp fields(module) do
    for {field, default} <- Map.from_struct(module.__struct__()), field != :__exception__ do
      {field, Atom.to_string(field), default}
    end
  end

  defp bad_target!(target) do
    raise ArgumentError,
          "cannot decode into #{inspect(target)}: expected a struct module, {module, only: fields}, " <>
            "a module with from_lua/1, :map, :list or a one element list of those"
  end

  # A table as `Lua.decode!/2` returns it is a list of pairs. No element of a
  # sequence looks like one: the only tuples among decoded values are tagged
  # with an atom that is not a key.
  defp normalize([]), do: %{}

  defp normalize([{key, _} | _] = pairs)
       when is_binary(key) or is_number(key) or is_boolean(key) or is_tuple(key) or key in [:inf, :neg_inf],
       do: Table.deep_cast(pairs)

  defp normalize(data), do: data

  defp build(data, {:struct, module, fields}) when is_map(data) and not is_struct(data) do
    found =
      for {field, key, default} <- fields, is_map_key(data, key) do
        {field, field_value(Map.fetch!(data, key), default)}
      end

    {:ok, struct!(module, found)}
  rescue
    # A missing `@enforce_keys` field.
    e in [ArgumentError] -> {:error, Exception.message(e)}
  end

  defp build(data, {:struct, _module, _fields}), do: {:error, "expected a table with named fields, got #{describe(data)}"}

  defp build(data, {:from_lua, module}) do
    case call_from_lua(module, data) do
      {:ok, value} -> {:ok, value}
      {:error, reason} -> {:error, format_reason(reason)}
      _other -> {:error, "from_lua/1 returned neither {:ok, value} nor {:error, reason}"}
    end
  end

  defp build(data, :map) when is_map(data) and not is_struct(data), do: {:ok, data}
  defp build(data, :map) when is_list(data), do: {:ok, Map.new(Enum.with_index(data, 1), fn {v, i} -> {i, v} end)}
  defp build(data, :map), do: {:error, "expected a table, got #{describe(data)}"}

  defp build(data, :list) when is_list(data), do: {:ok, data}
  defp build(data, :list) when data == %{}, do: {:ok, []}

  defp build(data, :list) when is_map(data) and not is_struct(data),
    do: {:error, "expected a sequence, but #{not_a_sequence(data)}"}

  defp build(data, :list), do: {:error, "expected a table, got #{describe(data)}"}

  defp build(data, {:list, plan}) do
    with {:ok, elements} <- build(data, :list), do: build_elements(elements, plan, 1, [])
  end

  defp build_elements([], _plan, _index, acc), do: {:ok, Enum.reverse(acc)}

  defp build_elements([element | rest], plan, index, acc) do
    case build(element, plan) do
      {:ok, value} -> build_elements(rest, plan, index + 1, [value | acc])
      {:error, reason} -> {:error, "element #{index}: #{reason}"}
    end
  end

  # An empty table in a field that holds a list is that list, empty.
  defp field_value(value, default) when value == %{} and is_list(default), do: []
  defp field_value(value, _default), do: value

  # An error from `from_lua/1` names the module it came from. A
  # `Lua.RuntimeException`, as a nested `cast!/2` raises, is left alone.
  defp call_from_lua(module, data) do
    module.from_lua(data)
  rescue
    e in [Lua.RuntimeException] ->
      reraise e, __STACKTRACE__

    e ->
      reason = "from_lua/1 raised #{inspect(e.__struct__)}: #{Exception.message(e)}"
      reraise exception({:from_lua, module}, reason), __STACKTRACE__
  catch
    # Left alone, it would pass through `pcall` and out of the evaluation.
    :throw, _value ->
      reraise exception({:from_lua, module}, "from_lua/1 threw"), __STACKTRACE__
  end

  defp format_reason(reason) when is_binary(reason), do: reason
  defp format_reason(reason) when is_exception(reason), do: Exception.message(reason)
  defp format_reason(reason), do: inspect(reason)

  # Why a map is not a sequence: the first of a key that is no integer, a key
  # below 1, or the first index with nothing at it.
  defp not_a_sequence(map) do
    keys = Map.keys(map)

    cond do
      (others = Enum.reject(keys, &is_integer/1)) != [] ->
        case Enum.min(others) do
          key when is_binary(key) -> "the table has the string key #{inspect(key, printable_limit: 50)}"
          key -> "the table has the key #{inspect(key, printable_limit: 50)}, which is not an integer"
        end

      (low = Enum.min(keys)) < 1 ->
        "the table has the key #{low}, and a sequence starts at 1"

      true ->
        "index #{first_hole(map, 1)} is missing"
    end
  end

  defp first_hole(map, index) when is_map_key(map, index), do: first_hole(map, index + 1)
  defp first_hole(_map, index), do: index

  defp describe(nil), do: "nil"
  defp describe(value) when is_boolean(value), do: "a boolean"
  defp describe(value) when is_number(value) or value in [:inf, :neg_inf, :nan], do: "a number"
  defp describe(value) when is_binary(value), do: "a string"
  defp describe(value) when is_list(value), do: "a sequence"
  defp describe({:userdata, _}), do: "userdata"
  # Left by a cycle, or passed to `cast!/2` without being decoded.
  defp describe({:tref, _}), do: "a table reference"
  defp describe(value) when is_map(value) and not is_struct(value), do: "a table"
  defp describe(_value), do: "a function"

  defp fail!(plan, reason), do: raise(exception(plan, reason))

  defp exception(plan, reason) do
    Lua.RuntimeException.exception(ArgumentError.exception("cannot decode into #{name(plan)}: #{reason}"))
  end

  defp name({:struct, module, _fields}), do: inspect(module)
  defp name({:from_lua, module}), do: inspect(module)
  defp name({:list, plan}), do: "[#{name(plan)}]"
  defp name(kind), do: inspect(kind)
end
