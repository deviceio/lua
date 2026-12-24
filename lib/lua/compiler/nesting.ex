defmodule Lua.Compiler.Nesting do
  @moduledoc """
  Refuses a chunk nested deeper than a given number of levels, as PUC-Lua does
  with its `LUAI_MAXCCALLS`.

  A level is a block (function bodies included), the right operand of a binary
  operator, the operand of a unary operator, a table field, a call argument or
  an index key. Chains that only nest to the left (`a + b + c`, `a.b.c`,
  `f()()`) and `elseif` branches do not add levels, and neither do parentheses,
  which the AST does not keep.
  """

  alias Lua.AST.Block
  alias Lua.AST.Chunk
  alias Lua.AST.Expr

  @doc """
  Returns `:ok`, or `{:error, message}` when `chunk` is nested deeper than
  `limit` levels.
  """
  @spec validate(Chunk.t(), pos_integer() | :infinity) :: :ok | {:error, String.t()}
  def validate(%Chunk{}, :infinity), do: :ok

  def validate(%Chunk{block: block}, limit) do
    if within?(block, limit),
      do: :ok,
      else: {:error, "too many C levels (limit is #{limit})"}
  end

  # `left` counts the levels still available.
  defp within?(%Block{stmts: stmts}, left), do: deeper?(stmts, left)
  defp within?(%Expr.BinOp{left: lhs, right: rhs}, left), do: within?(lhs, left) and deeper?(rhs, left)
  defp within?(%Expr.UnOp{operand: operand}, left), do: deeper?(operand, left)
  defp within?(%Expr.Table{fields: fields}, left), do: deeper?(fields, left)
  defp within?(%Expr.Call{func: func, args: args}, left), do: within?(func, left) and deeper?(args, left)

  defp within?(%Expr.MethodCall{object: object, args: args}, left), do: within?(object, left) and deeper?(args, left)

  defp within?(%Expr.Index{table: table, key: key}, left), do: within?(table, left) and deeper?(key, left)

  # Every other node adds no level of its own.
  defp within?(%_{} = node, left), do: node |> Map.from_struct() |> Map.delete(:meta) |> Map.values() |> within?(left)
  defp within?(nodes, left) when is_list(nodes), do: Enum.all?(nodes, &within?(&1, left))
  defp within?(node, left) when is_tuple(node), do: within?(Tuple.to_list(node), left)
  defp within?(_leaf, _left), do: true

  defp deeper?(_node, 0), do: false
  defp deeper?(node, left), do: within?(node, left - 1)
end
