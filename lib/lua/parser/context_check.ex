defmodule Lua.Parser.ContextCheck do
  @moduledoc """
  Checks the statements and expressions whose legality depends on what
  surrounds them:

    * `...` only in the main chunk, which is a vararg function, and in a
      function whose parameter list ends in `...` (Lua 5.3 §3.4.11). A nested
      function decides for itself: a non-vararg function inside a vararg one
      may not use the outer function's `...`, and a vararg function inside a
      non-vararg one may use its own.
    * `break` only inside a loop of the same function (§3.3.4).

  PUC-Lua rejects both while parsing, so this pass runs over the parsed chunk
  and reports the first offender in source order, with its position.

  The check lives with the parser, not the scope pass, because both are syntax
  errors: they need the token position `luac` reports, and `load` must return
  them as a `nil, message` pair rather than crash during compilation or fail
  only when the code runs.
  """

  alias Lua.AST.Chunk
  alias Lua.AST.Expr
  alias Lua.AST.Statement
  alias Lua.AST.Walker

  @type reason :: :vararg_outside_vararg_function | :break_outside_loop

  @doc """
  Returns `:ok`, or `{:error, reason, position}` for the first illegal `...` or
  `break`.
  """
  @spec check(Chunk.t()) :: :ok | {:error, reason(), map() | nil}
  def check(%Chunk{} = chunk) do
    case scan(chunk, true, false) do
      nil -> :ok
      {reason, position} -> {:error, reason, position}
    end
  end

  # Returns `{reason, position}` for the first offender under `node`, or nil.
  # `vararg?` and `loop?` describe the function and loops that enclose `node`.
  defp scan(%Expr.Vararg{meta: meta}, false, _loop?), do: {:vararg_outside_vararg_function, meta && meta.start}
  defp scan(%Statement.Break{meta: meta}, _vararg?, false), do: {:break_outside_loop, meta && meta.start}

  # A function body starts over: it has its own `...` and is in no loop.
  defp scan(%Expr.Function{params: params, body: body}, _, _), do: scan(body, :vararg in params, false)
  defp scan(%Statement.FuncDecl{params: params, body: body}, _, _), do: scan(body, :vararg in params, false)
  defp scan(%Statement.LocalFunc{params: params, body: body}, _, _), do: scan(body, :vararg in params, false)

  # Loop headers hold only expressions, where `break` can appear inside a
  # function literal alone, so the whole node counts as inside the loop.
  defp scan(%struct{} = node, vararg?, _loop?)
       when struct in [Statement.While, Statement.Repeat, Statement.ForNum, Statement.ForIn],
       do: scan_children(node, vararg?, true)

  defp scan(node, vararg?, loop?), do: scan_children(node, vararg?, loop?)

  defp scan_children(node, vararg?, loop?) do
    node
    |> Walker.children()
    |> Enum.find_value(&scan(&1, vararg?, loop?))
  end
end
