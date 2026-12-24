defmodule Lua.Compiler.LabelIndex do
  @moduledoc """
  The labels of one instruction block, indexed for `goto` resolution.

  `Lua.Compiler.GotoResolution` and `Lua.Compiler.Bytecode` each pick the
  target of every goto. Searching the block's instructions once per goto costs
  the number of gotos times the length of the block, so each indexes a block
  once and asks the index instead.
  """

  @typedoc """
  Label name to the blocks that declare it, each block's labels ordered by
  position. A block is keyed by its id, the root block by `nil`.
  """
  @opaque t :: %{optional(binary()) => %{optional(non_neg_integer() | nil) => tuple()}}

  @doc """
  Index `labels`, a list of `{name, block_path, position, value}` in ascending
  position order. A block path lists block ids innermost first, and an id names
  one block of a function. `value` is returned to the caller by `nearest/4`.
  """
  @spec new([{binary(), list(), non_neg_integer(), term()}]) :: t()
  def new(labels) do
    labels
    |> Enum.group_by(
      fn {name, block_path, _position, _value} -> {name, List.first(block_path)} end,
      fn {_name, _block_path, position, value} -> {position, value} end
    )
    |> Enum.reduce(%{}, fn {{name, block}, entries}, index ->
      entries = List.to_tuple(entries)
      Map.update(index, name, %{block => entries}, &Map.put(&1, block, entries))
    end)
  end

  @doc """
  The visible label called `name` nearest after position `from`, else the
  nearest before it.

  A label is visible to a goto when the label's block path is a suffix of the
  goto's: the label sits in the goto's own block or one enclosing it (Lua 5.3
  §3.3.4). Nested and sibling `do` blocks flattened into the same instruction
  list are therefore never considered.
  """
  @spec nearest(t(), binary(), list(), non_neg_integer()) :: {:ok, non_neg_integer(), term()} | :error
  def nearest(index, name, goto_path, from) do
    case Map.fetch(index, name) do
      {:ok, blocks} -> walk(goto_path, blocks, map_size(blocks), from, nil, nil)
      :error -> :error
    end
  end

  # Asks each block around the goto, innermost first, stopping once every block
  # that declares the name has been seen.
  defp walk(_path, _blocks, 0, _from, later, earlier), do: found(later || earlier)

  defp walk(path, blocks, unseen, from, later, earlier) do
    {block, rest} =
      case path do
        [block | rest] -> {block, rest}
        [] -> {nil, nil}
      end

    {unseen, later, earlier} =
      case blocks do
        %{^block => entries} ->
          split = first_after(entries, from, 0, tuple_size(entries))
          {unseen - 1, closest_later(later, entries, split), closest_earlier(earlier, entries, split)}

        _ ->
          {unseen, later, earlier}
      end

    case rest do
      nil -> found(later || earlier)
      rest -> walk(rest, blocks, unseen, from, later, earlier)
    end
  end

  defp found({position, value}), do: {:ok, position, value}
  defp found(nil), do: :error

  # Binary search for the index of the first entry positioned after `from`.
  defp first_after(_entries, _from, low, low), do: low

  defp first_after(entries, from, low, high) do
    middle = div(low + high, 2)
    {position, _value} = elem(entries, middle)

    if position > from do
      first_after(entries, from, low, middle)
    else
      first_after(entries, from, middle + 1, high)
    end
  end

  defp closest_later(best, entries, split) when split < tuple_size(entries) do
    {position, _value} = candidate = elem(entries, split)

    case best do
      {best_position, _best_value} when best_position < position -> best
      _ -> candidate
    end
  end

  defp closest_later(best, _entries, _split), do: best

  defp closest_earlier(best, entries, split) when split > 0 do
    {position, _value} = candidate = elem(entries, split - 1)

    case best do
      {best_position, _best_value} when best_position > position -> best
      _ -> candidate
    end
  end

  defp closest_earlier(best, _entries, _split), do: best
end
