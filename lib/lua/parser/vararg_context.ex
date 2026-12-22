defmodule Lua.Parser.VarargContext do
  @moduledoc """
  Checks that `...` only appears where Lua 5.3 §3.4.11 allows it: in the main
  chunk, which is a vararg function, and in a function whose parameter list
  ends in `...`.

  PUC-Lua rejects any other use while parsing, so this pass runs over the
  parsed chunk and reports the first offending `...` in source order, with
  its position. A nested function decides for itself: a non-vararg function
  inside a vararg one may not use the outer function's `...`, and a vararg
  function inside a non-vararg one may use its own.

  The check lives with the parser, not the scope pass, because it is a syntax
  error: it needs the token position luac reports, and `load` must return it
  as a `nil, message` pair rather than crash during compilation.
  """

  alias Lua.AST.Chunk
  alias Lua.AST.Expr
  alias Lua.AST.Statement
  alias Lua.AST.Walker

  @doc """
  Returns `:ok`, or `{:error, position}` of the first `...` outside a vararg
  function.
  """
  @spec check(Chunk.t()) :: :ok | {:error, map() | nil}
  def check(%Chunk{} = chunk) do
    case scan(chunk, true) do
      nil -> :ok
      {:found, position} -> {:error, position}
    end
  end

  # Returns `{:found, position}` for the first illegal `...` under `node`, or nil.
  defp scan(%Expr.Vararg{meta: meta}, false), do: {:found, meta && meta.start}
  defp scan(%Expr.Function{params: params, body: body}, _vararg?), do: scan(body, :vararg in params)
  defp scan(%Statement.FuncDecl{params: params, body: body}, _vararg?), do: scan(body, :vararg in params)
  defp scan(%Statement.LocalFunc{params: params, body: body}, _vararg?), do: scan(body, :vararg in params)

  defp scan(node, vararg?) do
    node
    |> Walker.children()
    |> Enum.find_value(&scan(&1, vararg?))
  end
end
