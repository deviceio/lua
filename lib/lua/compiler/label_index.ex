defmodule Lua.Compiler.LabelIndex do
  @moduledoc """
  The labels of one instruction block, indexed for `goto` resolution.

  `Lua.Compiler.GotoResolution` and `Lua.Compiler.Bytecode` each pick the
  target of every goto. Searching the block's instructions once per goto costs
  the number of gotos times the length of the block, so each indexes a block
  once and asks the index instead.
  """

  @typedoc """
  Label name to a trie over the lexical block paths that declare it. A node
  holds the labels of one block under `:labels`, ordered by position, and one
  child node per nested block id.
  """
  @opaque t :: %{optional(binary()) => node_t()}
  @typep node_t :: %{optional(:labels) => tuple(), optional(non_neg_integer()) => map()}

  @doc """
  Index `labels`, a list of `{name, block_path, position, value}` in ascending
  position order. `value` is returned to the caller by `nearest/4`.
  """
  @spec new([{binary(), list(), non_neg_integer(), term()}]) :: t()
  def new(labels) do
    labels
    |> Enum.group_by(
      fn {name, block_path, _position, _value} -> [name | block_path] end,
      fn {_name, _block_path, position, value} -> {position, value} end
    )
    |> Enum.reduce(%{}, fn {path, entries}, index -> put_block(index, path, List.to_tuple(entries)) end)
  end

  defp put_block(node, [], entries), do: Map.put(node, :labels, entries)
  defp put_block(node, [key | path], entries), do: Map.put(node, key, put_block(Map.get(node, key, %{}), path, entries))

  @doc """
  The visible label called `name` nearest after position `from`, else the
  nearest before it.

  A label is visible to a goto when the label's block path is a prefix of the
  goto's: the label sits in the goto's own block or one enclosing it (Lua 5.3
  §3.3.4). Nested and sibling `do` blocks flattened into the same instruction
  list are therefore never considered.
  """
  @spec nearest(t(), binary(), list(), non_neg_integer()) :: {:ok, non_neg_integer(), term()} | :error
  def nearest(index, name, goto_path, from) do
    case Map.fetch(index, name) do
      {:ok, node} -> walk(node, goto_path, from, nil, nil)
      :error -> :error
    end
  end

  # Follows the goto's path down the trie, so one lookup costs the depth the
  # label's declarations reach along it, not a key per prefix of the path.
  defp walk(node, path, from, later, earlier) do
    {later, earlier} =
      case node do
        %{labels: entries} ->
          split = first_after(entries, from, 0, tuple_size(entries))
          {closest_later(later, entries, split), closest_earlier(earlier, entries, split)}

        _ ->
          {later, earlier}
      end

    with [block | rest] <- path,
         %{^block => child} <- node do
      walk(child, rest, from, later, earlier)
    else
      _ -> found(later || earlier)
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
