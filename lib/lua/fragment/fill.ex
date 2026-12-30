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
  alias Lua.VM.Limits

  @min_integer -0x8000000000000000
  @max_integer 0x7FFFFFFFFFFFFFFF

  # How deep a value may nest, as `:max_nesting_depth` allows by default. Deeper
  # tables make a program that no Lua compiler takes.
  @max_depth 200

  # `holes` is a list of `{value, position}`, indexed like the template's holes.
  def fill(%{kind: kind, ast: ast, file: file}, holes) do
    env = %{holes: List.to_tuple(holes), file: file, written: written(ast)}
    %Fragment{kind: kind, ast: walk(ast, env)}
  end

  # The node one hole fills a value position with, or `:code` if the value holds
  # a fragment or a chunk anywhere inside it, a `Lua.Encoder`'s result included.
  def value_at(%{file: file}, holes, i) do
    case %{holes: holes, file: file} |> hole(i) |> expr(budget()) do
      {node, {_left, false}} -> {:ok, node}
      {_node, {_left, true}} -> :code
    end
  end

  # The variable names the template writes itself. A name hole filled with a
  # string may not be one of them: the string is data, and must not come to mean
  # a local of the template.
  defp written(ast) do
    collect(ast, MapSet.new())
  end

  defp collect(%_{} = node, acc) do
    acc = Enum.reduce(variables(node), acc, fn name, acc -> if is_binary(name), do: MapSet.put(acc, name), else: acc end)
    node |> Map.from_struct() |> Map.delete(:meta) |> Map.values() |> collect(acc)
  end

  defp collect([head | tail], acc), do: collect(tail, collect(head, acc))
  defp collect(tuple, acc) when is_tuple(tuple), do: collect(Tuple.to_list(tuple), acc)
  defp collect(_, acc), do: acc

  defp variables(%Expr.Var{name: name}), do: [name]
  defp variables(%Expr.Function{params: params}), do: params
  defp variables(%Statement.Local{names: names}), do: names
  defp variables(%Statement.LocalFunc{name: name, params: params}), do: [name | params]
  defp variables(%Statement.FuncDecl{name: [name | _], params: params}), do: [name | params]
  defp variables(%Statement.ForNum{var: var}), do: [var]
  defp variables(%Statement.ForIn{vars: vars}), do: vars
  defp variables(_), do: []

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

  defp walk(%Expr.Var{name: {:hole, i}}, env), do: value(hole(env, i))

  # `(#{x})`: the parentheses stay only where they change something.
  defp walk(%Expr.Paren{inner: %Expr.Var{name: {:hole, _}} = inner} = node, env) do
    case walk(inner, env) do
      %kind{} = filled when kind in [Expr.Call, Expr.MethodCall, Expr.Vararg] -> %{node | inner: filled}
      filled -> filled
    end
  end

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

  # An `else` which only holes were in, and which they left empty, is left out.
  defp walk(%Statement.If{else_block: %Block{stmts: [_ | _]}} = node, env) do
    case generic(node, env, []) do
      %{else_block: %Block{stmts: []}} = filled -> %{filled | else_block: nil}
      filled -> filled
    end
  end

  # A value there would be called as it stands, which only fails once the
  # program runs.
  defp walk(%Expr.Call{} = node, env) do
    with i when is_integer(i) <- target_hole(node.func),
         {value, _, _} = hole = hole(env, i),
         false <- match?(%kind{} when kind in [Fragment, Lua.Chunk], value) do
      fail(hole, value, not_callable(value))
    else
      _ -> %{node | func: walk(node.func, env), args: exprs(node.args, env)}
    end
  end

  defp walk(%Expr.MethodCall{} = node, env),
    do: %{node | object: walk(node.object, env), method: field_name(node.method, env), args: exprs(node.args, env)}

  defp walk(%Statement.Return{} = node, env), do: %{node | values: exprs(node.values, env)}

  defp walk(%Expr.Table{} = node, env) do
    filled = Enum.map(node.fields, &field(&1, env))
    %{node | fields: Enum.concat(filled), meta: recomment(node.meta, filled)}
  end

  defp walk(%Expr.Property{} = node, env),
    do: %{
      node
      | table: walk(node.table, env),
        field: field_name(node.field, env, ". To index with any string, write t[\#{key}]")
    }

  defp walk(%Expr.Function{} = node, env), do: %{node | params: params(node.params, env), body: walk(node.body, env)}

  defp walk(%Statement.LocalFunc{} = node, env),
    do: %{node | name: name(node.name, env), params: params(node.params, env), body: walk(node.body, env)}

  defp walk(%Statement.FuncDecl{} = node, env) do
    [first | fields] = node.name
    names = [name(first, env) | Enum.map(fields, &field_name(&1, env))]
    %{node | name: names, params: params(node.params, env), body: walk(node.body, env)}
  end

  defp walk(%Statement.Local{} = node, env),
    do: %{node | names: names(node.names, env), values: node.values && exprs(node.values, env)}

  defp walk(%Statement.ForNum{} = node, env) do
    node = %{node | var: name(node.var, env)}
    generic(node, env, [:var])
  end

  defp walk(%Statement.ForIn{} = node, env) do
    node = %{
      node
      | vars: names(node.vars, env),
        iterators: some(node, exprs(node.iterators, env), env, "value to loop over")
    }

    %{node | body: walk(node.body, env)}
  end

  defp walk(%Statement.Goto{} = node, env), do: %{node | label: field_name(node.label, env)}
  defp walk(%Statement.Label{} = node, env), do: %{node | name: field_name(node.name, env)}

  defp walk(%Statement.Assign{} = node, env) do
    targets = Enum.flat_map(node.targets, &targets(&1, env))

    %{
      node
      | targets: some(node, targets, env, "name to assign to"),
        values: some(node, exprs(node.values, env), env, "value to assign")
    }
  end

  defp walk(%_{} = node, env), do: generic(node, env, [])
  defp walk(list, env) when is_list(list), do: Enum.map(list, &walk(&1, env))
  defp walk(tuple, env) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> walk(env) |> List.to_tuple()
  defp walk(other, _env), do: other

  defp target_hole(%Expr.Var{name: {:hole, i}}), do: i
  defp target_hole(%Expr.Paren{inner: inner}), do: target_hole(inner)
  defp target_hole(_), do: nil

  defp string?(value), do: is_binary(value) or (is_atom(value) and value not in [nil, true, false])

  defp not_callable(value) do
    if string?(value) do
      name = to_string(value)
      "this would call the string #{inspect(name)}. For the function of that name, use #{var_call(name)}"
    else
      "only a function can be called here. Name one with Lua.Fragment.var/1"
    end
  end

  defp var_call(name) do
    case String.split(name, ".") do
      [_] -> "Lua.Fragment.var(#{inspect(name)})"
      path -> "Lua.Fragment.var(#{inspect(path)})"
    end
  end

  # What may be assigned to: a string is the variable of that name, and a list
  # of names is several of them.
  defp targets(%Expr.Var{name: {:hole, i}} = node, env) do
    env
    |> hole(i)
    |> each_name()
    |> Enum.map(fn {value, _, _} = hole ->
      if string?(value) do
        %{node | name: to_variable(hole, env, path_hint(value))}
      else
        target = value(hole)
        if assignable?(target), do: target, else: not_assignable(hole)
      end
    end)
  end

  # The template parsed, so a target that cannot be assigned to is a hole.
  defp targets(node, env) do
    target = walk(node, env)
    if assignable?(target), do: [target], else: not_assignable(hole(env, target_hole(node)))
  end

  @spec not_assignable(term()) :: no_return()
  defp not_assignable({value, _, _} = hole), do: fail(hole, value, "only a name, a field or an index can be assigned to")

  defp path_hint(value) do
    name = to_string(value)

    if String.contains?(name, ".") and Enum.all?(String.split(name, "."), &Lexer.name?/1),
      do: ". For a path, pass #{var_call(name)}",
      else: ""
  end

  defp names(names, env) do
    Enum.flat_map(names, fn
      {:hole, i} ->
        {value, _, _} = hole = hole(env, i)

        case each_name(hole) do
          [] -> fail(hole, value, "there must be at least one name here")
          holes -> Enum.map(holes, &to_variable(&1, env))
        end

      name ->
        [name]
    end)
  end

  # One hole where names go may hold several, as a list or a splice.
  defp each_name({value, _, _} = hole) do
    case value do
      %Fragment{kind: :splice, ast: items} when is_list(items) -> numbered(hole, items)
      items when is_list(items) -> numbered(hole, items)
      _ -> [hole]
    end
  end

  defp numbered(hole, items) do
    if List.improper?(items), do: fail(hole, items, "an improper list has no Lua form")

    items |> Enum.with_index(1) |> Enum.map(fn {item, i} -> push(hole, item, i) end)
  end

  # `nodes` is empty only when the holes in the list were.
  defp some(_node, [_ | _] = nodes, _env, _what), do: nodes

  defp some(node, [], env, what) do
    {value, _, _} = hole = hole(env, first_hole(node))
    fail(hole, value, "there must be at least one #{what}")
  end

  defp first_hole(node) do
    {:ok, i} = find_hole(node)
    i
  end

  defp find_hole({:hole, i}), do: {:ok, i}
  defp find_hole(%_{} = node), do: node |> Map.from_struct() |> Map.delete(:meta) |> Map.values() |> find_hole()
  defp find_hole(tuple) when is_tuple(tuple), do: find_hole(Tuple.to_list(tuple))
  defp find_hole([head | tail]), do: with(:none <- find_hole(head), do: find_hole(tail))
  defp find_hole(_), do: :none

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
            hole
            |> splice_fields()
            |> Enum.map(fn
              {:list, expr} -> expr
              _ -> fail(hole, elem(hole, 0), "named fields only go inside a table")
            end)

          hole ->
            [value(hole)]
        end

      node ->
        [walk(node, env)]
    end)
  end

  defp field({:list, %Expr.Var{name: {:hole, i}}}, env) do
    case hole(env, i) do
      {%Fragment{kind: :splice}, _, _} = hole -> splice_fields(hole)
      hole -> [{:list, value(hole)}]
    end
  end

  defp field({:list, expr}, env), do: [{:list, walk(expr, env)}]
  defp field({:record, key, value}, env), do: [{:record, walk(key, env), walk(value, env)}]

  # A hole may stand for no field or several. The comments before a field stay
  # before the first of them, and those after it after the last.
  defp recomment(%{metadata: %{field_comments: comments} = metadata} = meta, filled) do
    {comments, left} =
      comments
      |> Enum.zip(filled)
      |> Enum.flat_map_reduce([], fn
        {%{before: before, after: trailing}, []}, carried ->
          {[], carried ++ before ++ trailing}

        {%{before: before, after: trailing}, fields}, carried ->
          entries = Enum.map(fields, fn _ -> %{before: [], after: []} end)
          entries = List.update_at(entries, 0, &%{&1 | before: carried ++ before})
          {List.update_at(entries, -1, &%{&1 | after: trailing}), []}
      end)

    dangling = left ++ metadata.dangling_comments
    %{meta | metadata: %{metadata | field_comments: comments, dangling_comments: dangling}}
  end

  defp recomment(meta, _filled), do: meta

  # A value can hold one list many times over, and so stand for far more than the
  # memory it takes. The budget is `{left, code?}`: how many more values may be
  # written for one hole, and whether any of them was code.
  defp budget, do: {Limits.max_element_count(), false}

  defp value(hole), do: hole |> expr(budget()) |> elem(0)

  defp splice_fields(hole), do: hole |> splice_fields(budget()) |> elem(0)

  defp code({left, _}), do: {left, true}

  defp splice_fields({%Fragment{kind: :splice, ast: items}, info, path} = hole, left) do
    case items do
      map when is_map(map) and not is_struct(map) ->
        record_fields(Enum.sort(map), info, path, spend(hole, left))

      list when is_list(list) ->
        if list != [] and Keyword.keyword?(list) do
          record_fields(list, info, path, spend(hole, left))
        else
          {fields, left} =
            list
            |> Enum.with_index(1)
            |> Enum.map_reduce(spend(hole, left), fn
              {%Fragment{kind: :splice} = inner, i}, left ->
                splice_fields({inner, info, [i | path]}, left)

              {value, i}, left ->
                {expr, left} = expr({value, info, [i | path]}, left)
                {[{:list, expr}], left}
            end)

          {Enum.concat(fields), left}
        end

      other ->
        fail({other, info, path}, other, "splice/1 takes a list, a keyword list or a map")
    end
  end

  defp stmts(hole), do: hole |> stmts(budget()) |> elem(0)

  defp stmts({value, _, _} = hole, left) do
    left = spend(hole, left)

    case value do
      none when none in [nil, false] ->
        {[], left}

      list when is_list(list) ->
        {stmts, left} =
          list |> Enum.with_index(1) |> Enum.map_reduce(left, fn {item, i}, left -> stmts(push(hole, item, i), left) end)

        {Enum.concat(stmts), left}

      %Fragment{kind: :splice, ast: items} when is_list(items) ->
        stmts(put_elem(hole, 0, items), left)

      _ ->
        case statements(value) do
          # Every statement is one more, however few pieces they came in.
          {:ok, stmts} ->
            {stmts, spend(hole, left, length(stmts))}

          :error ->
            fail(
              hole,
              value,
              "a hole on its own line takes statements: a fragment, a list of them, or nil or false for nothing"
            )
        end
    end
  end

  defp spend(hole, budget, count \\ 1)

  defp spend(_hole, {left, code?}, count) when count <= left, do: {left - count, code?}

  defp spend(hole, _budget, _count),
    do: fail(hole, elem(hole, 0), "it stands for more than #{Limits.max_element_count()} values")

  defp params(params, env) do
    params =
      Enum.flat_map(params, fn
        {:hole, i} ->
          env |> hole(i) |> each_name() |> Enum.map(&param(&1, env))

        name ->
          [name]
      end)

    case Enum.drop_while(params, &(&1 != :vararg)) do
      [:vararg, _ | _] -> misplaced_vararg(env)
      _ -> params
    end
  end

  defp param({:..., _, _}, _env), do: :vararg

  defp param({:vararg, _, _} = hole, _env) do
    fail(
      hole,
      :vararg,
      "a function's variable arguments are written :..., and a parameter of this name is the string \"vararg\""
    )
  end

  defp param(hole, env), do: to_variable(hole, env)

  @spec misplaced_vararg(map()) :: no_return()
  defp misplaced_vararg(env) do
    holes = Tuple.to_list(env.holes)
    i = Enum.find_index(holes, fn {value, _} -> vararg?(value) end) || 0
    {value, _, _} = hole = hole(env, i)
    fail(hole, value, ":... must be the last parameter")
  end

  defp vararg?(:...), do: true
  defp vararg?(%Fragment{kind: :splice, ast: items}), do: vararg?(items)
  defp vararg?(items) when is_list(items), do: :... in items
  defp vararg?(_), do: false

  # A name that is a variable, and one that is only a field, method or label.
  defp name({:hole, i}, env), do: to_variable(hole(env, i), env)
  defp name(name, _env), do: name

  defp field_name(name, env, hint \\ "")
  defp field_name({:hole, i}, env, hint), do: to_name(hole(env, i), hint)
  defp field_name(name, _env, _hint), do: name

  defp to_variable({value, _, _} = hole, env, hint \\ "") do
    name = to_name(hole, hint)

    cond do
      name == "_ENV" ->
        fail(hole, value, "_ENV holds the globals, and a value may not take it over")

      match?(%Fragment{}, value) or not MapSet.member?(env.written, name) ->
        name

      true ->
        fail(
          hole,
          value,
          "the template already uses the name #{inspect(name)}, which a value may not take over. " <>
            "Pass Lua.Fragment.var/1 if that is meant"
        )
    end
  end

  defp to_name({value, _, _} = hole, hint) do
    case value do
      %Fragment{kind: :expr, ast: %Expr.Var{name: name}} ->
        name

      name when is_binary(name) or (is_atom(name) and name not in [nil, true, false]) ->
        string = to_string(name)
        if Lexer.name?(string), do: string, else: fail(hole, value, "it is not a Lua name" <> hint)

      %Fragment{kind: :expr, ast: %kind{}} when kind in [Expr.Property, Expr.Index] ->
        fail(hole, value, "only a single name goes here, not a path")

      _ ->
        fail(hole, value, "a name hole takes a string, an atom or Lua.Fragment.var/1")
    end
  end

  # Values

  defp expr({value, info, path} = hole, left) do
    left = spend(hole, left)

    case value do
      %Fragment{kind: :expr, ast: %Expr.Var{name: "_ENV"}} ->
        fail(hole, value, "_ENV holds the globals, and a value may not take it over")

      %Fragment{kind: :expr, ast: ast} ->
        {ast, code(left)}

      %Fragment{kind: :block, ast: %Block{stmts: [%Statement.CallStmt{call: call}]}} ->
        {call, code(left)}

      %Lua.Chunk{} ->
        case statements(value) do
          {:ok, [%Statement.CallStmt{call: call}]} -> {call, code(left)}
          _ -> fail(hole, value, "statements cannot stand where a value goes")
        end

      %Fragment{kind: :block} ->
        fail(hole, value, "statements cannot stand where a value goes")

      %Fragment{kind: :splice} ->
        fail(hole, value, "a splice needs an argument, table or return list")

      nil ->
        {%Expr.Nil{}, left}

      boolean when is_boolean(boolean) ->
        {%Expr.Bool{value: boolean}, left}

      integer when is_integer(integer) and integer >= @min_integer and integer <= @max_integer ->
        {%Expr.Number{value: integer}, left}

      integer when is_integer(integer) ->
        fail(hole, value, "the integer does not fit in 64 bits")

      float when is_float(float) ->
        {%Expr.Number{value: float}, left}

      special when special in [:inf, :neg_inf, :nan] ->
        {%Expr.Number{value: special}, left}

      string when is_binary(string) ->
        {%Expr.String{value: string}, left}

      atom when is_atom(atom) ->
        {%Expr.String{value: Atom.to_string(atom)}, left}

      list when is_list(list) ->
        check_depth(hole)
        table(list, info, path, hole, left)

      %display{}
      when display in [Lua.VM.Display.Table, Lua.VM.Display.Userdata, Lua.VM.Display.Closure, Lua.VM.Display.NativeFunc] ->
        state_value(hole, value)

      {tag, _} when tag in [:tref, :udref] ->
        state_value(hole, value)

      {:lua_closure, _, _} ->
        state_value(hole, value)

      %Lua.Program{} ->
        fail(hole, value, "a compiled program cannot be a piece. Use the fragment it was made from")

      %struct{} = data ->
        if !Lua.Encoder.impl_for(data) do
          fail(
            hole,
            value,
            "#{inspect(struct)} has no Lua.Encoder implementation. If the struct is yours, derive one above " <>
              "its defstruct, naming the fields Lua may see:\n\n    @derive {Lua.Encoder, only: [...]}\n\n" <>
              "Otherwise convert it to a map or a list first, or write `defimpl Lua.Encoder, for: #{inspect(struct)}`"
          )
        end

        info = Map.update(info, :expanded, 1, &(&1 + 1))

        if info.expanded > Limits.max_encoder_depth() do
          fail(hole, value, "its Lua.Encoder expands more than #{Limits.max_encoder_depth()} structs")
        end

        case Lua.Encoder.to_lua(data) do
          {:userdata, _} -> fail(hole, value, "userdata has no Lua source form")
          encoded -> expr({encoded, info, path}, left)
        end

      map when is_map(map) ->
        check_depth(hole)
        {fields, left} = record_fields(Enum.sort(map), info, path, left)
        {%Expr.Table{fields: fields}, left}

      tuple when is_tuple(tuple) ->
        fail(
          hole,
          value,
          "a tuple has no Lua form. Use a list, or a map, such as `Map.new(pairs)`, for a table with string keys"
        )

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

  defp table(list, info, path, hole, left) do
    cond do
      List.improper?(list) ->
        fail(hole, list, "an improper list has no Lua form")

      list != [] and Keyword.keyword?(list) ->
        {fields, left} = record_fields(list, info, path, left)
        {%Expr.Table{fields: fields}, left}

      true ->
        {fields, left} =
          list
          |> Enum.with_index(1)
          |> Enum.map_reduce(left, fn {value, i}, left ->
            {expr, left} = expr({value, info, [i | path]}, left)
            {{:list, expr}, left}
          end)

        {%Expr.Table{fields: fields}, left}
    end
  end

  # The keys and values `Lua.encode!/2` would give: of two pairs naming one key
  # the later wins, and a field whose value is nil does not exist.
  defp record_fields(pairs, info, path, left) do
    pairs
    |> Enum.map(fn {key, value} -> {lua_key(key, info, path), value} end)
    |> Enum.reverse()
    |> Enum.uniq_by(&elem(&1, 0))
    |> Enum.reverse()
    |> Enum.reject(fn {_, value} -> value == nil end)
    |> Enum.map_reduce(left, fn {key, value}, left ->
      here = [key | path]
      {key, left} = expr({key, info, here}, left)
      {value, left} = expr({value, info, here}, left)
      {{:record, key, value}, left}
    end)
  end

  defp lua_key(key, _info, _path) when is_boolean(key) or is_binary(key) or is_number(key), do: key
  defp lua_key(key, _info, _path) when key in [:inf, :neg_inf], do: key
  defp lua_key(key, _info, _path) when is_atom(key) and key != :nan, do: Atom.to_string(key)

  defp lua_key(key, info, path),
    do: fail({key, info, [key | path]}, key, "a table key must be a string, atom, number or boolean")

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
