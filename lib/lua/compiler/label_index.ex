defmodule Lua.Compiler.LabelIndex do
  @moduledoc """
  The labels of one instruction block, indexed for `goto` resolution.

  `Lua.Compiler.GotoResolution` and `Lua.Compiler.Bytecode` each pick the
  target of every goto. Searching the block's instructions once per goto costs
  the number of gotos times the length of the block, so each indexes a block
  once and asks the index instead.
  """

  @typedoc "Labels grouped by name and lexical block path, ordered by position."
  @opaque t :: %{{binary(), list()} => tuple()}

  @doc """
  Index `labels`, a list of `{name, block_path, position, value}` in ascending
  position order. `value` is returned to the caller by `nearest/4`.
  """
  @spec new([{binary(), list(), non_neg_integer(), term()}]) :: t()
  def new(labels) do
    labels
    |> Enum.group_by(
      fn {name, block_path, _position, _value} -> {name, block_path} end,
      fn {_name, _block_path, position, value} -> {position, value} end
    )
    |> Map.new(fn {key, entries} -> {key, List.to_tuple(entries)} end)
  end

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
    {later, earlier} =
      Enum.reduce(0..length(goto_path), {nil, nil}, fn depth, {later, earlier} ->
        case Map.fetch(index, {name, Enum.take(goto_path, depth)}) do
          {:ok, entries} ->
            split = first_after(entries, from, 0, tuple_size(entries))
            {closest_later(later, entries, split), closest_earlier(earlier, entries, split)}

          :error ->
            {later, earlier}
        end
      end)

    case later || earlier do
      {position, value} -> {:ok, position, value}
      nil -> :error
    end
  end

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
