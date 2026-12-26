defmodule Lua.Table do
  @moduledoc """
  In Lua, [tables](https://www.lua.org/pil/2.5.html) are the fundamental datastructure,
  which are used both as associative arrays (maps), and arrays (lists).

  `Lua.Table` provides some utilities for working with Lua tables when passed back to
  Elixir.
  """

  import Lua.VM.Special, only: [is_lua_number: 1]

  @reserved_words ~w(and break do else elseif end false for function goto if in
                     local nil not or repeat return then true until while)

  @doc """
  Converts a Lua table into a list of its values.

  A sequence, a table whose keys are exactly the integers `1..n`, comes back in
  index order at any size, whatever order the pairs are in.

      iex> Lua.Table.as_list([{1, "a"}, {2, "b"}, {3, "c"}])
      ["a", "b", "c"]

      iex> Lua.Table.as_list([{2, "b"}, {1, "a"}, {3, "c"}])
      ["a", "b", "c"]

  Any other input (holes, string keys, keys that don't start at 1) keeps every
  value, in the order the pairs are given. `Lua.decode!/2` doesn't promise an
  order for those, so pass `:sort` if you need the values in key order.

      iex> Lua.Table.as_list([{5, "b"}, {2, "a"}])
      ["b", "a"]

      iex> Lua.Table.as_list([{5, "b"}, {2, "a"}], sort: true)
      ["a", "b"]

  ## Options

    * `:sort` - (default `false`) when `true`, values are ordered by key: numbers
      first, then everything else. Sequences are in index order either way.

  ## Returns

  A list of the table's values. The keys are dropped.
  """
  @spec as_list([{term(), term()}], keyword()) :: [term()]
  def as_list(values, opts \\ []) do
    opts = Keyword.validate!(opts, sort: false)

    case sequence_values(values) do
      {:ok, ordered} -> ordered
      :error -> unordered_values(values, Keyword.fetch!(opts, :sort))
    end
  end

  defp unordered_values(pairs, sort?) do
    pairs = if sort?, do: Enum.sort_by(pairs, fn {key, _} -> sort_rank(key) end), else: pairs

    Enum.map(pairs, fn {_, v} -> v end)
  end

  # The values in index order when the keys are exactly the integers 1..n, in
  # linear time. Pairs already in order, which is what decoding gives up to 32
  # entries, take one pass. Otherwise each value is placed at its index.
  defp sequence_values(pairs), do: ordered_values(pairs, pairs, 1, [])

  defp ordered_values([{index, value} | rest], pairs, index, acc),
    do: ordered_values(rest, pairs, index + 1, [value | acc])

  defp ordered_values([], _pairs, _next, acc), do: {:ok, :lists.reverse(acc)}

  defp ordered_values([{key, _} | _], pairs, _next, _acc) when is_integer(key), do: placed_values(pairs, length(pairs))

  defp ordered_values([{_key, _} | _], _pairs, _next, _acc), do: :error

  defp placed_values(pairs, count) do
    if Enum.all?(pairs, fn {key, _} -> is_integer(key) and key >= 1 and key <= count end) do
      # A repeated key leaves another index unfilled.
      missing = make_ref()
      values = count |> :erlang.make_tuple(missing, pairs) |> Tuple.to_list()

      if :lists.member(missing, values), do: :error, else: {:ok, values}
    else
      :error
    end
  end

  # Term order puts the atoms standing for infinity above every number.
  defp sort_rank(:neg_inf), do: {0, 0}
  defp sort_rank(number) when is_number(number), do: {1, number}
  defp sort_rank(:inf), do: {2, 0}
  defp sort_rank(key), do: {3, key}

  @doc """
  Converts a Lua table into a map

      iex> Lua.Table.as_map([{"a", 1}, {"b", 2}])
      %{"a" => 1, "b" => 2}
  """
  @spec as_map([{term(), term()}]) :: map()
  def as_map(values) do
    Map.new(values)
  end

  @doc """
  Converts a Lua table into a string representing
  a Lua table literal

      iex> Lua.Table.as_string([{"a", 1}, {"b", 2}])
      "{a = 1, b = 2}"

  A sequence, a table whose keys are exactly the integers `1..n`, is written
  as a list in index order, at any size

      iex> Lua.Table.as_string([{2, "bar"}, {1, "foo"}])
      ~S[{"foo", "bar"}]

  Any other table is written with every key, numbers first, then the rest in
  order

      iex> Lua.Table.as_string([{"x", 1}, {4, "d"}, {1, "a"}])
      ~S<{[1] = "a", [4] = "d", x = 1}>

  Lists are treated as lists

      iex> Lua.Table.as_string(["a", "b", "c"])
      ~S[{"a", "b", "c"}]

  Regular maps are always treated as tables

      iex> Lua.Table.as_string(%{1 => "foo", "bar" => "baz"})
      ~S<{[1] = "foo", bar = "baz"}>

  ### Options
  * `:formatter` - A 2-arity function used to format values before serialization. The key and value
  are passed as arguments. If there is no key, it will default to `nil`.

  ## Returns

  A string containing the Lua table literal.
  """
  @spec as_string(list() | map(), keyword()) :: String.t()
  def as_string(table, opts \\ []) do
    opts = Keyword.validate!(opts, formatter: &default_formatter/2)

    "{" <> print_table(table, opts[:formatter]) <> "}"
  end

  defp default_formatter(_key, value), do: value

  defp print_table([{_, _} | _] = pairs, formatter) do
    case sequence_values(pairs) do
      {:ok, values} ->
        join(Enum.with_index(values, fn value, index -> format_value(index + 1, value, formatter) end))

      :error ->
        print_keyed(pairs, formatter)
    end
  end

  # List
  defp print_table([value | _] = list, formatter) when not is_tuple(value) do
    join(Enum.map(list, &format_value(nil, &1, formatter)))
  end

  # Table
  defp print_table(table, formatter), do: print_keyed(table, formatter)

  defp print_keyed(table, formatter) do
    table
    |> Enum.sort_by(fn {key, _} -> sort_rank(key) end)
    |> Enum.map(fn {key, value} -> "#{format_key(key)} = #{format_value(key, value, formatter)}" end)
    |> join()
  end

  defp join(entries), do: entries |> Enum.intersperse(", ") |> IO.iodata_to_binary()

  defp valid_identifier?(identifier) do
    identifier not in @reserved_words and Regex.match?(~r/\A[A-Za-z_][A-Za-z0-9_]*\z/, identifier)
  end

  defp format_key(number) when is_lua_number(number) do
    ["[", format_number(number), "]"]
  end

  defp format_key(key) when is_boolean(key), do: ["[", Atom.to_string(key), "]"]

  defp format_key(key) do
    key = to_string(key)

    if valid_identifier?(key) do
      key
    else
      ["[\"", escape_key(key), "\"]"]
    end
  end

  defp escape_key(key) do
    String.replace(key, ["\\", "\"", "\n", "\r"], fn
      "\n" -> "\\n"
      "\r" -> "\\r"
      char -> "\\" <> char
    end)
  end

  # Lua has no names for these, so write expressions that evaluate to them.
  defp format_number(:inf), do: "1e9999"
  defp format_number(:neg_inf), do: "-1e9999"
  defp format_number(:nan), do: "(0/0)"
  defp format_number(number), do: to_string(number)

  defp format_value(key, value, formatter) do
    case formatter.(key, value) do
      list when is_list(list) -> "{#{print_table(list, formatter)}}"
      map when is_map(map) -> "{#{print_table(map, formatter)}}"
      {:userdata, _value} -> inspect("<userdata>")
      true -> "true"
      false -> "false"
      nil -> nil
      number when is_lua_number(number) -> format_number(number)
      other -> inspect(other)
    end
  end

  @doc """
  Converts a Lua table into more "native" feeling lists and
  maps, deeply traversing any sub-tables.

  A sequence, a table whose keys are exactly the integers `1..n`, becomes a list
  in index order, at any size.

      iex> Lua.Table.deep_cast([{"a", 1}, {"b", [{2, 4}, {1, 3}]}])
      %{"a" => 1, "b" => [3, 4]}

  Any other table (holes, string keys, keys that don't start at 1, or a mix)
  becomes a map that keeps every key.

      iex> Lua.Table.deep_cast([{1, "a"}, {3, "c"}, {"x", 1}])
      %{1 => "a", 3 => "c", "x" => 1}

  An empty table becomes an empty map, as Lua can't tell it from an empty list.

      iex> Lua.Table.deep_cast([])
      %{}

  ## Returns

  A list for a sequence, otherwise a map. Nested tables are cast recursively.
  """
  @spec deep_cast([{term(), term()}]) :: list() | map()
  def deep_cast([]), do: %{}

  def deep_cast(pairs) do
    case sequence_values(pairs) do
      {:ok, values} -> Enum.map(values, &cast_value/1)
      :error -> Map.new(pairs, fn {k, v} -> {k, cast_value(v)} end)
    end
  end

  defp cast_value(value) when is_list(value), do: deep_cast(value)
  defp cast_value(value), do: value
end
