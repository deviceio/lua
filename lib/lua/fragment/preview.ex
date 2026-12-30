defmodule Lua.Fragment.Preview do
  @moduledoc false
  # A short, one-line view of the Lua in a fragment or a chunk, for `inspect/1`
  # and for error messages.

  alias Lua.Fragment

  @width 60
  # A preview is one line, so a tree larger or deeper than this is not printed
  # for it.
  @max_depth 500
  @max_nodes 50_000

  # The first line of the Lua and how many lines there are, or `:error` when the
  # tree cannot be printed or is too large to. `inspect/1` must not raise.
  def lines(piece) do
    if too_large?(piece), do: :error, else: print_lines(piece)
  rescue
    _ -> :error
  end

  defp too_large?(%Fragment{} = fragment) do
    %{depth: depth, nodes: nodes} = Fragment.size(fragment)
    depth > @max_depth or nodes > @max_nodes
  end

  defp too_large?(_piece), do: false

  defp print_lines(piece) do
    case piece |> Fragment.to_source() |> String.split("\n", trim: true) do
      [] -> {:ok, "", 0}
      [first | _] = lines -> {:ok, clip(first), length(lines)}
    end
  end

  def describe(piece, noun) do
    case lines(piece) do
      {:ok, line, count} when count <= 1 -> line
      {:ok, line, count} -> "#{noun}, #{count} lines: #{String.trim_trailing(line, " ...")} ..."
      :error -> noun
    end
  end

  defp clip(line) do
    if String.length(line) > @width, do: String.slice(line, 0, @width) <> " ...", else: line
  end
end
