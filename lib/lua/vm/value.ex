defmodule Lua.VM.Value do
  @moduledoc """
  Shared utilities for working with Lua values in the VM.

  Provides type inspection, truthiness, string conversion, number parsing,
  sequence length computation, and value encoding/decoding used by both
  the executor and stdlib.
  """

  import Lua.VM.Special, only: [is_special: 1, is_lua_number: 1]

  alias Lua.Numeral
  alias Lua.Util
  alias Lua.VM.Display
  alias Lua.VM.FloatFormat
  alias Lua.VM.FunctionSize
  alias Lua.VM.GC
  alias Lua.VM.Limits
  alias Lua.VM.State
  alias Lua.VM.Table

  @doc """
  Returns the Lua type name as a string for the given value.
  """
  @spec type_name(term()) :: String.t()
  def type_name(nil), do: "nil"
  def type_name(v) when is_boolean(v), do: "boolean"
  def type_name(v) when is_integer(v), do: "number"
  def type_name(v) when is_float(v), do: "number"
  def type_name(v) when is_special(v), do: "number"
  def type_name(v) when is_binary(v), do: "string"
  def type_name({:tref, _}), do: "table"
  def type_name({:lua_closure, _, _}), do: "function"
  def type_name({:compiled_closure, _, _}), do: "function"
  def type_name({:native_func, _}), do: "function"
  def type_name({:udref, _}), do: "userdata"
  def type_name(_), do: "userdata"

  @doc """
  Returns whether a Lua value is truthy.

  In Lua, only `nil` and `false` are falsy. Everything else is truthy.
  """
  @spec truthy?(term()) :: boolean()
  def truthy?(nil), do: false
  def truthy?(false), do: false
  def truthy?(_), do: true

  @doc """
  Converts a Lua value to its string representation.
  """
  @spec to_string(term()) :: String.t()
  def to_string(nil), do: "nil"
  def to_string(true), do: "true"
  def to_string(false), do: "false"
  def to_string(v) when is_integer(v), do: Integer.to_string(v)

  def to_string(v) when is_float(v), do: FloatFormat.to_lua(v)

  def to_string(:inf), do: "inf"
  def to_string(:neg_inf), do: "-inf"
  def to_string(:nan), do: "nan"
  def to_string(v) when is_binary(v), do: v

  def to_string({:tref, id}), do: "table: 0x#{address(id)}"

  # PUC-Lua renders functions as `function: 0x<addr>`; the suite and host
  # code that calls `tostring` on a function rely on the `function:` prefix.
  # There is no stable identity to print like a table's tref id, so derive a
  # deterministic pseudo-address from the term itself.
  def to_string({:lua_closure, _, _} = f), do: "function: 0x#{address(:erlang.phash2(f))}"
  def to_string({:compiled_closure, _, _} = f), do: "function: 0x#{address(:erlang.phash2(f))}"
  # An Elixir function can hold the same captured term along more paths than a
  # hash could ever walk. One measured as small is hashed whole. Any other gets
  # its address from a bounded outline, which two large functions that differ
  # only deep inside can share.
  def to_string({:native_func, fun} = f) do
    id = if FunctionSize.quick_to_hash?(fun), do: :erlang.phash2(f), else: GC.function_mark(fun)
    "function: 0x#{address(id)}"
  end

  def to_string(other), do: inspect(other)

  defp address(id), do: String.pad_leading(Integer.to_string(id, 16), 14, "0")

  @doc """
  Converts a string to a number the way Lua 5.3 coerces strings, ignoring
  surrounding whitespace. Returns `nil` if the string is not a numeral.
  """
  @spec parse_number(String.t()) :: number() | :inf | :neg_inf | nil
  def parse_number(str) do
    case Numeral.parse(String.trim(str)) do
      {:ok, number} -> number
      :error -> nil
    end
  end

  @doc """
  Computes the Lua sequence length of a table's data map.

  Finds the largest N where keys 1..N are all present.
  """
  @spec sequence_length(map()) :: non_neg_integer()
  def sequence_length(data) do
    do_sequence_length(data, 1)
  end

  defp do_sequence_length(data, n) do
    if Map.has_key?(data, n), do: do_sequence_length(data, n + 1), else: n - 1
  end

  # --- Encoding (Elixir → Lua VM) ---

  @doc """
  Encodes an Elixir value into the Lua VM's internal representation.

  Structs are encoded through the `Lua.Encoder` protocol.

  Returns `{encoded_value, state}` since encoding maps and lists allocates tables.
  """
  @spec encode(term(), State.t(), (fun(), State.t() -> {term(), State.t()})) :: {term(), State.t()}
  def encode(value, state, fun_wrapper \\ &default_fun_wrapper/2), do: do_encode(value, state, fun_wrapper, 0)

  # `depth` counts the `Lua.Encoder` expansions above the value.
  defp do_encode(nil, state, _fun_wrapper, _depth), do: {nil, state}
  defp do_encode(value, state, _fun_wrapper, _depth) when is_boolean(value), do: {value, state}
  defp do_encode(value, state, _fun_wrapper, _depth) when is_number(value), do: {value, state}
  defp do_encode(v, state, _fun_wrapper, _depth) when is_special(v), do: {v, state}
  defp do_encode(value, state, _fun_wrapper, _depth) when is_binary(value), do: {value, state}
  defp do_encode(value, state, _fun_wrapper, _depth) when is_atom(value), do: {Atom.to_string(value), state}

  defp do_encode(fun, state, fun_wrapper, _depth) when is_function(fun, 1) or is_function(fun, 2),
    do: fun_wrapper.(fun, state)

  defp do_encode({:userdata, value}, state, _fun_wrapper, _depth) do
    State.alloc_userdata(state, value)
  end

  # A reference reaches this only from inside a map or list: callers pass one
  # that stands alone straight through. An id does not say which state it came
  # from, so a nested one is refused. `decode/2` also leaves a bare
  # `{:tref, id}` wherever a table contains itself.
  defp do_encode({:tref, _} = ref, _state, _fun_wrapper, _depth), do: raise_nested_reference!(inspect(ref))
  defp do_encode({:udref, _} = ref, _state, _fun_wrapper, _depth), do: raise_nested_reference!(inspect(ref))
  defp do_encode({:native_func, _}, _state, _fun_wrapper, _depth), do: raise_nested_reference!("a function")
  defp do_encode({:lua_closure, _, _}, _state, _fun_wrapper, _depth), do: raise_nested_reference!("a function")
  defp do_encode({:compiled_closure, _, _}, _state, _fun_wrapper, _depth), do: raise_nested_reference!("a function")

  # Structs are maps, so without this clause a bare `%MyStruct{}` would encode
  # to a Lua table carrying every field and a `"__struct__"` key.
  # A reference as `decode: false` hands it out is a struct around the reference.
  defp do_encode(%display{} = wrapped, state, fun_wrapper, depth)
       when display in [Display.Table, Display.Userdata, Display.Closure, Display.NativeFunc] do
    do_encode(Display.unwrap(wrapped), state, fun_wrapper, depth)
  end

  defp do_encode(%module{} = struct, state, fun_wrapper, depth) do
    encoder = Lua.Encoder.impl_for(struct) || raise_no_encoder!(module)
    if depth >= Limits.max_encoder_depth(), do: raise_encoder_depth!(module)

    result = Display.unwrap(call_encoder(encoder, struct))

    cond do
      Util.encoded?(result) -> {result, state}
      opaque?(result) -> raise_opaque_result!(module, result)
      true -> do_encode(result, state, fun_wrapper, depth + 1)
    end
  end

  defp do_encode(map, state, fun_wrapper, depth) when is_map(map) do
    {data, state} =
      Enum.reduce(map, {%{}, state}, fn {k, v}, {data, state} ->
        key = encode_key(k)
        {encoded_v, state} = do_encode(v, state, fun_wrapper, depth)
        {Map.put(data, key, encoded_v), state}
      end)

    State.alloc_table(state, data)
  end

  defp do_encode(list, state, fun_wrapper, depth) when is_list(list) do
    cond do
      # `[table, table]` has the shape of a keyword list, and would turn into a
      # table keyed "tref" with the ids for values.
      reference = Enum.find(list, &reference_pair?/1) ->
        raise_nested_reference!(inspect(reference))

      keyword_list?(list) ->
        {data, state} =
          Enum.reduce(list, {%{}, state}, fn {k, v}, {data, state} ->
            key = encode_key(k)
            {encoded_v, state} = do_encode(v, state, fun_wrapper, depth)
            {Map.put(data, key, encoded_v), state}
          end)

        State.alloc_table(state, data)

      # `decode/2` returns a table as a list of `{key, value}` pairs with
      # binary/number keys. That shape has no positional encoding (each pair
      # is a bare 2-tuple matching no `encode/3` clause), so it would crash
      # with a raw `FunctionClauseError`. Refuse it with an actionable message
      # instead, mirroring the struct and cyclic-tref clauses above.
      decoded_pair_list?(list) ->
        raise Lua.RuntimeException, """
        cannot encode a list of {key, value} pairs into a Lua value. This is the \
        shape `Lua.eval!/2` and `Lua.decode!/2` produce for a table, and it does \
        not round-trip back into the VM. Build a map instead (nested tables need \
        to be maps too, so `Map.new/1` on the top level alone is not enough), or \
        evaluate with `decode: false` to keep the table reference, which can be \
        passed back to `Lua.set!/3` unchanged.\
        """

      true ->
        {data, state} =
          list
          |> Enum.with_index(1)
          |> Enum.reduce({%{}, state}, fn {v, idx}, {data, state} ->
            {encoded_v, state} = do_encode(v, state, fun_wrapper, depth)
            {Map.put(data, idx, encoded_v), state}
          end)

        State.alloc_table(state, data)
    end
  end

  # An `ArgumentError` or `FunctionClauseError` from an implementation is its
  # own bug. Wrapped here, `Lua.encode!/2` does not report it as a value it
  # could not encode.
  defp call_encoder(encoder, %module{} = struct) do
    encoder.to_lua(struct)
  rescue
    e in [ArgumentError, FunctionClauseError] -> reraise Lua.RuntimeException, e, __STACKTRACE__
  catch
    # Left alone, it would pass through `pcall` and out of the evaluation. The
    # thrown value may hold host data, so the message leaves it out.
    :throw, _value ->
      reraise Lua.RuntimeException,
              ArgumentError.exception("cannot encode #{inspect(module)} struct into a Lua value: its Lua.Encoder threw"),
              __STACKTRACE__
  end

  defp opaque?({:userdata, _}), do: false
  defp opaque?(term), do: is_tuple(term) or is_pid(term) or is_reference(term) or is_port(term)

  defp raise_opaque_result!(module, result) do
    kind =
      cond do
        is_tuple(result) -> "a tuple"
        is_pid(result) -> "a pid"
        is_reference(result) -> "a reference"
        true -> "a port"
      end

    raise Lua.RuntimeException,
          ArgumentError.exception(
            "cannot encode #{inspect(module)} struct into a Lua value: its Lua.Encoder returned #{kind}"
          )
  end

  defp raise_nested_reference!(what) do
    raise Lua.RuntimeException,
          "cannot encode #{what} nested inside a map or list. A value already in Lua form " <>
            "(a table, function or userdata reference) passes only on its own, such as one of " <>
            "a function's return values, because it does not say which Lua state it belongs to. " <>
            "Pass it on its own, or copy it: `Lua.Table.deep_cast(Lua.decode!(lua, ref))` " <>
            "gives a plain map or list. A `{:tref, id}` also marks a cyclic table that decoding " <>
            "left in place rather than walking forever: evaluate with `decode: false` to keep " <>
            "a reference to the whole table."
  end

  # Host exceptions, so `pcall` does not see them. They name the struct's module
  # and leave its fields out.
  defp raise_no_encoder!(module) do
    raise Lua.RuntimeException,
          ArgumentError.exception(
            "cannot encode #{inspect(module)} struct into a Lua value: it has no Lua.Encoder " <>
              "implementation. Derive one naming the fields Lua may see " <>
              "(`@derive {Lua.Encoder, only: [...]}` above its defstruct), implement it with " <>
              "`defimpl Lua.Encoder, for: #{inspect(module)}`, or convert it to a plain map first."
          )
  end

  defp raise_encoder_depth!(module) do
    raise Lua.RuntimeException,
          ArgumentError.exception(
            "cannot encode #{inspect(module)} struct into a Lua value: Lua.Encoder expanded " <>
              "more than #{Limits.max_encoder_depth()} structs inside one another. Does an " <>
              "implementation return the value it was given?"
          )
  end

  # Default function wrapper, preserving the raw-state calling convention for
  # low-level callers. `Lua.set!/3` and `Lua.encode!/2` inject their own
  # wrapper so callbacks receive the public `t:Lua.t/0` instead.
  defp default_fun_wrapper(fun, state) when is_function(fun, 2), do: {{:native_func, fun}, state}

  defp default_fun_wrapper(fun, state) when is_function(fun, 1) do
    {{:native_func, fn args, st -> {List.wrap(fun.(args)), st} end}, state}
  end

  @doc """
  Encodes a list of Elixir values, threading state through each encoding.

  Returns `{encoded_values, state}`.
  """
  @spec encode_list([term()], State.t()) :: {[term()], State.t()}
  def encode_list(values, state) do
    {reversed, state} =
      Enum.reduce(values, {[], state}, fn v, {acc, state} ->
        {encoded, state} = encode(v, state)
        {[encoded | acc], state}
      end)

    {Enum.reverse(reversed), state}
  end

  # A key has to be a Lua value once atoms are named. A struct or tuple left in
  # a table as it is would show all its fields to a script calling `tostring` on
  # it. Atom keys become Lua strings, except `true`/`false`, which stay booleans,
  # and the atoms standing for numbers. NaN may not be a key.
  defp encode_key(key) when is_boolean(key) or key in [:inf, :neg_inf], do: key
  defp encode_key(:nan), do: raise(Lua.RuntimeException, "cannot encode a table with a NaN key: table index is NaN")
  defp encode_key(key) when is_atom(key), do: Atom.to_string(key)
  # The usual keys are Lua values as they stand: nothing to unwrap or to check.
  defp encode_key(key) when is_binary(key) or is_number(key), do: key

  defp encode_key(key) do
    key = Display.unwrap(key)
    if Util.encoded?(key), do: key, else: raise_key!(key)
  end

  # Leaves the key itself out, which may hold host data.
  @doc false
  def raise_key!(key) do
    kind =
      case key do
        %module{} -> "a #{inspect(module)} struct"
        _ -> "a term that is not a Lua value"
      end

    raise Lua.RuntimeException,
          ArgumentError.exception("cannot encode #{kind} as a table key: use a string or a number")
  end

  defp reference_pair?({tag, id}) when tag in [:tref, :udref], do: is_integer(id)
  defp reference_pair?({:native_func, fun}), do: is_function(fun)
  defp reference_pair?(_), do: false

  defp keyword_list?([{k, _v} | rest]) when is_atom(k), do: keyword_list?(rest)
  defp keyword_list?([]), do: true
  defp keyword_list?(_), do: false

  # A non-empty list where every element is a `{key, value}` pair with a binary
  # or number key: the common shape `decode/2` returns for a Lua table (boolean
  # and table keys decode to other shapes and are not matched). The empty
  # list is already handled by `keyword_list?/1`, so this never matches `[]`.
  defp decoded_pair_list?([{k, _v} | rest]) when is_binary(k) or is_lua_number(k), do: decoded_pair_list?(rest)

  defp decoded_pair_list?([]), do: true
  defp decoded_pair_list?(_), do: false

  # --- Decoding (Lua VM → Elixir) ---

  @doc """
  Decodes a Lua VM value into an Elixir-friendly representation.

  Tables become lists of `{key, decoded_value}` tuples; functions pass
  through as-is. Each table is decoded once and reused; a reference back to
  a table still being decoded stays a `{:tref, id}`.

  Raises `Lua.RuntimeException` past `state.cold.max_decode_nodes`. The value
  and every table entry count as one node, a shared table once per place, and
  a string one more node per #{Limits.decode_bytes_per_node()} bytes.
  """
  @spec decode(term(), State.t()) :: term()
  def decode(value, %State{} = state) do
    [decoded] = decode_list([value], state)
    decoded
  end

  @doc """
  Decodes a list of Lua VM values as one walk, sharing tables and the
  `max_decode_nodes` budget across them.
  """
  @spec decode_list([term()], State.t()) :: [term()]
  def decode_list(values, %State{} = state), do: decode_results(values, state, %{}, 0)

  # The walk threads two values: `memo`, every table already decoded as
  # `id => {decoded, subtree_nodes}`, and `used`, the nodes charged so far.
  # `open` holds the tables on the current path, so it only goes down.
  defp decode_results([], _state, _memo, _used), do: []

  defp decode_results([value | rest], state, memo, used) do
    used = reserve_nodes!(used, 1 + Limits.string_decode_nodes(value), state)
    {decoded, memo, used} = decode_value(value, state, %{}, memo, used)
    [decoded | decode_results(rest, state, memo, used)]
  end

  # A reused table is charged its `subtree_nodes` again, so the budget counts
  # the expanded size without re-walking it.
  defp decode_value({:tref, id} = ref, state, open, memo, used) do
    case memo do
      %{^id => {decoded, subtree_nodes}} -> {decoded, memo, reserve_nodes!(used, subtree_nodes, state)}
      %{} when is_map_key(open, id) -> {ref, memo, used}
      %{} -> decode_table(ref, state, open, memo, used)
    end
  end

  defp decode_value({:udref, _} = ref, state, _open, memo, used),
    do: {{:userdata, State.get_userdata(state, ref)}, memo, used}

  defp decode_value(value, _state, _open, memo, used), do: {value, memo, used}

  defp decode_table({:tref, id}, state, open, memo, used_before) do
    table = State.fetch_table!(state, id)
    used = reserve_nodes!(used_before, Table.entry_count(table), state)

    case entries(Table.to_map(table)) do
      # Nothing to share or reuse, so an empty table stays out of the memo.
      [] ->
        {[], memo, used}

      entries ->
        used = reserve_string_nodes!(used, entries, state)

        # Entries with no table or userdata value are already decoded.
        {decoded, memo, used} =
          if references?(entries),
            do: decode_entries(entries, state, Map.put(open, id, true), memo, used, []),
            else: {entries, memo, used}

        {decoded, Map.put(memo, id, {decoded, used - used_before}), used}
    end
  end

  # A decoded list is in the order `Enum` walks the map. `:maps.to_list/1` gives
  # the same order, more cheaply, up to 32 keys, and a different one past that.
  defp entries(map) when map_size(map) <= 32, do: :maps.to_list(map)
  defp entries(map), do: :lists.reverse(:maps.fold(&prepend_entry/3, [], map))

  defp prepend_entry(key, value, acc), do: [{key, value} | acc]

  defp references?([{_key, {tag, _}} | _rest]) when tag in [:tref, :udref], do: true
  defp references?([_entry | rest]), do: references?(rest)
  defp references?([]), do: false

  defp decode_entries([{key, {tag, _} = ref} | rest], state, open, memo, used, acc) when tag in [:tref, :udref] do
    {decoded, memo, used} = decode_value(ref, state, open, memo, used)
    decode_entries(rest, state, open, memo, used, [{key, decoded} | acc])
  end

  # Reuse the entry tuple when its value decodes to itself.
  defp decode_entries([entry | rest], state, open, memo, used, acc),
    do: decode_entries(rest, state, open, memo, used, [entry | acc])

  defp decode_entries([], _state, _open, memo, used, acc), do: {:lists.reverse(acc), memo, used}

  # The decoded term shares a string wherever it appears, but a host that
  # serializes it (JSON) copies it once per place.
  defp reserve_string_nodes!(used, _entries, %State{cold: %{max_decode_nodes: :infinity}}), do: used
  defp reserve_string_nodes!(used, entries, state), do: reserve_nodes!(used, string_nodes(entries, 0), state)

  defp string_nodes([{key, value} | rest], nodes),
    do: string_nodes(rest, nodes + Limits.string_decode_nodes(key) + Limits.string_decode_nodes(value))

  defp string_nodes([], nodes), do: nodes

  defp reserve_nodes!(used, nodes, %State{cold: %{max_decode_nodes: max_decode_nodes}}) do
    case Limits.reserve_decode_nodes(used, nodes, max_decode_nodes) do
      {:ok, used} ->
        used

      :exhausted ->
        raise Lua.RuntimeException,
              ArgumentError.exception("decoded value exceeds :max_decode_nodes (#{max_decode_nodes})")
    end
  end
end
