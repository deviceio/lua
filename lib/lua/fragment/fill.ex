defmodule Lua.Fragment.Fill do
  @moduledoc false
  # Turns Elixir values into syntax tree nodes and puts them in the holes of a
  # parsed template. Nothing here ever produces or reads Lua text, so a value
  # cannot become code.

  alias Lua.AST.Block
  alias Lua.AST.Expr
  alias Lua.AST.Statement
  alias Lua.Fragment
  alias Lua.Lexer

  @min_integer -0x8000000000000000
  @max_integer 0x7FFFFFFFFFFFFFFF

  # How deep a value may nest, as `:max_nesting_depth` allows by default. Deeper
  # tables make a program that no Lua compiler takes.
  @max_depth 200

  # `holes` is a list of `{value, position}`, indexed like the template's holes.
  def fill(%{kind: kind, ast: ast, file: file}, holes) do
    env = %{holes: List.to_tuple(holes), file: file}
    %Fragment{kind: kind, ast: walk(ast, env)}
  end

  # Applies `fun` to every syntax tree node, children first.
  def deep(%_{} = node, fun) do
    node |> Map.from_struct() |> Enum.reduce(node, &deep_field(&1, &2, fun)) |> fun.()
  end

  def deep(list, fun) when is_list(list), do: Enum.map(list, &deep(&1, fun))
  def deep(tuple, fun) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> deep(fun) |> List.to_tuple()
  def deep(other, _fun), do: other

  # Calls `fun` on every node, for checks which change nothing.
  def each(%_{} = node, fun) do
    fun.(node)
    node |> Map.from_struct() |> Map.delete(:meta) |> Map.values() |> each(fun)
  end

  def each([head | tail], fun) do
    each(head, fun)
    each(tail, fun)
  end

  def each(tuple, fun) when is_tuple(tuple), do: each(Tuple.to_list(tuple), fun)
  def each(_other, _fun), do: :ok

  defp deep_field({:meta, _}, node, _fun), do: node
  defp deep_field({key, value}, node, fun), do: Map.put(node, key, deep(value, fun))

  # The statements of anything that can stand where statements go.
  def statements(%Fragment{kind: :block, ast: %Block{stmts: stmts}}), do: {:ok, stmts}

  def statements(%Fragment{kind: :expr, ast: %kind{} = call}) when kind in [Expr.Call, Expr.MethodCall],
    do: {:ok, [%Statement.CallStmt{call: call, meta: call.meta}]}

  def statements(%Lua.Chunk{} = chunk) do
    case Map.get(chunk, :ast) do
      nil -> :error
      ast -> {:ok, ast.stmts}
    end
  end

  def statements(_), do: :error

  # Walking the template

  defp walk(%Expr.Var{name: {:hole, i}}, env), do: expr(hole(env, i))

  defp walk(%Expr.String{value: {:hole, i}} = node, env) do
    {value, _, _} = hole = hole(env, i)

    case value do
      key when is_binary(key) -> %{node | value: key}
      key when is_atom(key) and key not in [nil, true, false] -> %{node | value: Atom.to_string(key)}
      _ -> fail(hole, value, "a table key written as \#{} = value takes a string or an atom")
    end
  end

  defp walk(%Statement.CallStmt{call: %Expr.Var{name: {:hole, i}}}, env), do: {:splice, stmts(hole(env, i))}

  defp walk(%Block{stmts: stmts} = block, env) do
    stmts =
      Enum.flat_map(stmts, fn stmt ->
        case walk(stmt, env) do
          {:splice, stmts} -> stmts
          stmt -> [stmt]
        end
      end)

    %{block | stmts: stmts}
  end

  defp walk(%Expr.Call{} = node, env), do: %{node | func: walk(node.func, env), args: exprs(node.args, env)}

  defp walk(%Expr.MethodCall{} = node, env),
    do: %{node | object: walk(node.object, env), method: name(node.method, env), args: exprs(node.args, env)}

  defp walk(%Statement.Return{} = node, env), do: %{node | values: exprs(node.values, env)}
  defp walk(%Expr.Table{} = node, env), do: %{node | fields: Enum.flat_map(node.fields, &field(&1, env))}
  defp walk(%Expr.Property{} = node, env), do: %{node | table: walk(node.table, env), field: name(node.field, env)}
  defp walk(%Expr.Function{} = node, env), do: %{node | params: params(node.params, env), body: walk(node.body, env)}

  defp walk(%Statement.LocalFunc{} = node, env),
    do: %{node | name: name(node.name, env), params: params(node.params, env), body: walk(node.body, env)}

  defp walk(%Statement.FuncDecl{} = node, env) do
    %{node | name: Enum.map(node.name, &name(&1, env)), params: params(node.params, env), body: walk(node.body, env)}
  end

  defp walk(%Statement.Local{} = node, env),
    do: %{node | names: Enum.map(node.names, &name(&1, env)), values: walk(node.values, env)}

  defp walk(%Statement.ForNum{} = node, env) do
    node = %{node | var: name(node.var, env)}
    generic(node, env, [:var])
  end

  defp walk(%Statement.ForIn{} = node, env) do
    node = %{node | vars: Enum.map(node.vars, &name(&1, env))}
    generic(node, env, [:vars])
  end

  defp walk(%Statement.Goto{} = node, env), do: %{node | label: name(node.label, env)}
  defp walk(%Statement.Label{} = node, env), do: %{node | name: name(node.name, env)}

  defp walk(%Statement.Assign{} = node, env) do
    targets = walk(node.targets, env)

    case Enum.find(Enum.zip(node.targets, targets), fn {_, target} -> not assignable?(target) end) do
      nil ->
        %{node | targets: targets, values: walk(node.values, env)}

      # The template parsed, so a target that cannot be assigned to is a hole.
      {%Expr.Var{name: {:hole, i}}, _} ->
        {value, _, _} = hole = hole(env, i)
        fail(hole, value, "only a name, a field or an index can be assigned to")
    end
  end

  defp walk(%_{} = node, env), do: generic(node, env, [])
  defp walk(list, env) when is_list(list), do: Enum.map(list, &walk(&1, env))
  defp walk(tuple, env) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> walk(env) |> List.to_tuple()
  defp walk(other, _env), do: other

  defp assignable?(%kind{}), do: kind in [Expr.Var, Expr.Property, Expr.Index]

  defp generic(node, env, skip) do
    node
    |> Map.from_struct()
    |> Map.drop([:meta | skip])
    |> Enum.reduce(node, fn {key, value}, acc -> Map.put(acc, key, walk(value, env)) end)
  end

  defp hole(env, i) do
    {value, position} = elem(env.holes, i)
    {value, Map.put(position, :file, env.file), []}
  end

  # Positions

  # An argument or return list: a splice becomes several values, or none.
  defp exprs(nodes, env) do
    Enum.flat_map(nodes, fn
      %Expr.Var{name: {:hole, i}} ->
        case hole(env, i) do
          {%Fragment{kind: :splice}, _, _} = hole ->
            Enum.map(splice_fields(hole), fn
              {:list, expr} -> expr
              _ -> fail(hole, elem(hole, 0), "named fields only go inside a table")
            end)

          hole ->
            [expr(hole)]
        end

      node ->
        [walk(node, env)]
    end)
  end

  defp field({:list, %Expr.Var{name: {:hole, i}}}, env) do
    case hole(env, i) do
      {%Fragment{kind: :splice}, _, _} = hole -> splice_fields(hole)
      hole -> [{:list, expr(hole)}]
    end
  end

  defp field({:list, expr}, env), do: [{:list, walk(expr, env)}]
  defp field({:record, key, value}, env), do: [{:record, walk(key, env), walk(value, env)}]

  defp splice_fields({%Fragment{kind: :splice, ast: items}, info, path}) do
    case items do
      map when is_map(map) and not is_struct(map) ->
        record_fields(Enum.sort(map), info, path)

      list when is_list(list) ->
        if list != [] and Keyword.keyword?(list) do
          record_fields(list, info, path)
        else
          list
          |> Enum.with_index(1)
          |> Enum.flat_map(fn
            {%Fragment{kind: :splice} = inner, i} -> splice_fields({inner, info, [i | path]})
            {value, i} -> [{:list, expr({value, info, [i | path]})}]
          end)
        end

      other ->
        fail({other, info, path}, other, "splice/1 takes a list, a keyword list or a map")
    end
  end

  defp stmts({value, _, _} = hole) do
    case value do
      nil ->
        []

      list when is_list(list) ->
        list |> Enum.with_index(1) |> Enum.flat_map(fn {item, i} -> stmts(push(hole, item, i)) end)

      %Fragment{kind: :splice, ast: items} when is_list(items) ->
        stmts(put_elem(hole, 0, items))

      _ ->
        case statements(value) do
          {:ok, stmts} -> stmts
          :error -> fail(hole, value, "a hole on its own line takes statements: a fragment, a list of them, or nil")
        end
    end
  end

  defp params(params, env) do
    Enum.flat_map(params, fn
      :vararg ->
        [:vararg]

      {:hole, i} ->
        case hole(env, i) do
          {%Fragment{kind: :splice, ast: names}, info, path} when is_list(names) ->
            Enum.map(names, &to_name({&1, info, path}))

          hole ->
            [to_name(hole)]
        end

      name ->
        [name]
    end)
  end

  defp name({:hole, i}, env), do: to_name(hole(env, i))
  defp name(name, _env), do: name

  defp to_name({value, _, _} = hole) do
    case value do
      %Fragment{kind: :expr, ast: %Expr.Var{name: name}} ->
        name

      name when is_binary(name) or (is_atom(name) and name not in [nil, true, false]) ->
        string = to_string(name)
        if Lexer.name?(string), do: string, else: fail(hole, value, "it is not a Lua name")

      _ ->
        fail(hole, value, "a name hole takes a string, an atom or Lua.Fragment.var/1")
    end
  end

  # Values

  defp expr({value, info, path} = hole) do
    case value do
      %Fragment{kind: :expr, ast: ast} ->
        ast

      %Fragment{kind: :block, ast: %Block{stmts: [%Statement.CallStmt{call: call}]}} ->
        call

      %Lua.Chunk{} ->
        case statements(value) do
          {:ok, [%Statement.CallStmt{call: call}]} -> call
          _ -> fail(hole, value, "statements cannot stand where a value goes")
        end

      %Fragment{kind: :block} ->
        fail(hole, value, "statements cannot stand where a value goes")

      %Fragment{kind: :splice} ->
        fail(hole, value, "a splice needs an argument, table or return list")

      nil ->
        %Expr.Nil{}

      boolean when is_boolean(boolean) ->
        %Expr.Bool{value: boolean}

      integer when is_integer(integer) and integer >= @min_integer and integer <= @max_integer ->
        %Expr.Number{value: integer}

      integer when is_integer(integer) ->
        fail(hole, value, "the integer does not fit in 64 bits")

      float when is_float(float) ->
        %Expr.Number{value: float}

      special when special in [:inf, :neg_inf, :nan] ->
        %Expr.Number{value: special}

      string when is_binary(string) ->
        %Expr.String{value: string}

      atom when is_atom(atom) ->
        %Expr.String{value: Atom.to_string(atom)}

      list when is_list(list) ->
        check_depth(hole)
        table(list, info, path, hole)

      %display{}
      when display in [Lua.VM.Display.Table, Lua.VM.Display.Userdata, Lua.VM.Display.Closure, Lua.VM.Display.NativeFunc] ->
        state_value(hole, value)

      {tag, _} when tag in [:tref, :udref] ->
        state_value(hole, value)

      {:lua_closure, _, _} ->
        state_value(hole, value)

      %struct{} = data ->
        if !Lua.Encoder.impl_for(data) do
          fail(
            hole,
            value,
            "#{inspect(struct)} has no Lua.Encoder implementation. Derive one above its defstruct, " <>
              "naming the fields Lua may see:\n\n    @derive {Lua.Encoder, only: [...]}\n"
          )
        end

        case Lua.Encoder.to_lua(data) do
          {:userdata, _} -> fail(hole, value, "userdata has no Lua source form")
          %^struct{} -> fail(hole, value, "its Lua.Encoder implementation returns another #{inspect(struct)}")
          encoded -> expr({encoded, info, path})
        end

      map when is_map(map) ->
        check_depth(hole)
        %Expr.Table{fields: record_fields(Enum.sort(map), info, path)}

      tuple when is_tuple(tuple) ->
        fail(hole, value, "a tuple has no Lua form. Use a list, or a map for a table with string keys")

      _ ->
        fail(hole, value, "#{kind(value)} has no Lua form")
    end
  end

  @spec state_value(term(), term()) :: no_return()
  defp state_value(hole, value) do
    fail(hole, value, "it belongs to a running Lua state, and has no Lua source. Decode it first")
  end

  defp check_depth({value, _, path} = hole) do
    if length(path) >= @max_depth, do: fail(hole, value, "it is nested more than #{@max_depth} tables deep")
  end

  defp table(list, info, path, hole) do
    cond do
      List.improper?(list) ->
        fail(hole, list, "an improper list has no Lua form")

      list != [] and Keyword.keyword?(list) ->
        %Expr.Table{fields: record_fields(list, info, path)}

      true ->
        fields = list |> Enum.with_index(1) |> Enum.map(fn {value, i} -> {:list, expr({value, info, [i | path]})} end)
        %Expr.Table{fields: fields}
    end
  end

  # A field whose value is nil does not exist in a Lua table, so it is left out.
  defp record_fields(pairs, info, path) do
    for {key, value} <- pairs, value != nil do
      here = [key | path]

      key_value =
        case key do
          key when is_boolean(key) or is_binary(key) or is_number(key) -> key
          key when is_atom(key) and key not in [nil, :nan] -> Atom.to_string(key)
          _ -> fail({key, info, here}, key, "a table key must be a string, atom, number or boolean")
        end

      {:record, expr({key_value, info, here}), expr({value, info, here})}
    end
  end

  defp push({_, info, path}, value, key), do: {value, info, [key | path]}

  defp fail({_, info, path}, value, reason) do
    raise Fragment.Error,
      reason: reason,
      value: value,
      hole: info.text,
      path: [info.text | Enum.reverse(path)],
      file: info.file,
      line: info.line,
      column: info.column,
      excerpt: {info.excerpt, info.at, info.width}
  end

  defp kind(value) when is_pid(value), do: "a pid"
  defp kind(value) when is_function(value), do: "a function"
  defp kind(value) when is_reference(value), do: "a reference"
  defp kind(value) when is_port(value), do: "a port"
  defp kind(_), do: "this value"
end
