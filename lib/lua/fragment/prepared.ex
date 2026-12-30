defmodule Lua.Fragment.Prepared do
  @moduledoc false
  # A `~LUA` template whose holes all take values is compiled once, as its module
  # compiles, with a constant standing for each hole. Filling such a template
  # keeps the values, and running it writes them over the constants, which gives
  # the prototype that compiling the filled template would have given.
  #
  # The values that take this path are those with nothing but values in them:
  # `nil`, booleans, numbers, strings and tables of these. A table is made by one
  # instruction, `Lua.VM.Literal`, anew each time it runs. A hole holding code,
  # however far inside its value, is filled and compiled as every other template
  # is.

  alias Lua.AST.Block
  alias Lua.AST.Expr
  alias Lua.AST.Statement
  alias Lua.Compiler.Bytecode
  alias Lua.Compiler.Prototype
  alias Lua.Fragment
  alias Lua.Fragment.Fill

  @op_load_constant Bytecode.op_load_constant()
  @op_load_table Bytecode.op_load_table()

  @type t :: %{
          paths: [[term()]],
          proto: Prototype.t(),
          size: map(),
          fixed: [non_neg_integer()],
          text_bytes: non_neg_integer()
        }

  # What can be prepared of a parsed template, or nil. `paths` leads to each
  # hole's node, in the order of the holes.
  @spec build(map(), pos_integer()) :: t() | nil
  def build(template, holes) do
    case attempt(template, holes) do
      {:error, _reason} -> nil
      prepared -> prepared
    end
  end

  # As `build/2`, saying why when what stops it is that the template does not
  # compile.
  @spec attempt(map(), pos_integer()) :: t() | nil | {:error, String.t()}
  # An expression does not run by itself, so there is nothing to prepare.
  def attempt(%{kind: :expr}, _holes), do: nil

  def attempt(%{kind: kind, ast: ast}, holes) do
    with {:ok, found} <- find(ast, [], []),
         paths = found |> Enum.sort() |> Enum.map(&elem(&1, 1)),
         true <- Enum.map(Enum.sort(found), &elem(&1, 0)) == Enum.to_list(0..(holes - 1)),
         {:ok, proto, size} <- compile(kind, put_all(ast, paths, &%Expr.Number{value: {:lua_param, &1}})) do
      text = Fragment.to_source(%Fragment{kind: kind, ast: put_all(ast, paths, fn _ -> %Expr.Nil{} end)})

      %{
        paths: paths,
        proto: proto,
        size: size,
        fixed: proto |> folded([]) |> Enum.uniq(),
        text_bytes: byte_size(text)
      }
    else
      {:error, reason} -> {:error, reason}
      _ -> nil
    end
  end

  # A label is only part of where each line came from, so a prepared template
  # keeps what was compiled.
  def label(%{proto: proto} = prepared, label), do: %{prepared | proto: proto |> relabel(label) |> Fragment.renamed()}

  defp relabel(proto, label) do
    origins = Enum.map(proto.origins, fn {line, origin} -> {line, %{origin | label: origin.label || label}} end)
    %{proto | origins: origins, prototypes: Enum.map(proto.prototypes, &relabel(&1, label))}
  end

  # The filled template, as `Lua.Fragment.Fill.fill/2` would give it.
  def fill(%{kind: kind, ast: ast} = template, prepared, holes) do
    case values(template, prepared, holes) do
      {:ok, found} ->
        nodes = found |> Enum.map(&elem(&1, 0)) |> List.to_tuple()
        values = found |> Enum.map(&elem(&1, 1)) |> List.to_tuple()
        measure = Enum.reduce(found, {0, 0}, fn {_, _, depth, count}, {d, c} -> {max(d, depth), c + count} end)
        ast = put_all(ast, prepared.paths, &elem(nodes, &1))
        %Fragment{kind: kind, ast: ast, prepared: {prepared, values, measure}}

      :error ->
        Fill.fill(template, holes)
    end
  end

  # The `Lua.Chunk` format of a program filled with these values: a table is
  # made by `load_table`.
  @doc false
  def format(values) do
    if values |> Tuple.to_list() |> Enum.any?(&match?({kind, _} when kind in [:list, :record], &1)), do: 3, else: 2
  end

  # The prototype of a filled template.
  def prototype(%{proto: proto}, values), do: write(proto, values)

  # Each hole's node, what is written over its constant, and how deep and how
  # many parts it adds. `:error` if a hole holds code.
  defp values(template, %{fixed: fixed}, holes) do
    tuple = List.to_tuple(holes)

    holes
    |> Enum.with_index()
    |> Enum.reduce_while([], fn {{value, _}, i}, found ->
      with false <- code?(value),
           {:ok, node} <- Fill.value_at(template, tuple, i),
           {:ok, constant, depth, count} <- constant(node),
           # A boolean and a table have instructions of their own. Where the
           # hole's constant was folded into another instruction, they cannot.
           false <- (is_boolean(constant) or depth > 0) and i in fixed do
        {:cont, [{node, constant, depth, count} | found]}
      else
        _ -> {:halt, :error}
      end
    end)
    |> case do
      :error -> :error
      found -> {:ok, Enum.reverse(found)}
    end
  end

  defp code?(%Fragment{}), do: true
  defp code?(%Lua.Chunk{}), do: true
  defp code?(_), do: false

  # What a node of nothing but values is as a constant, with a table as the
  # description `Lua.VM.Literal` takes.
  defp constant(%Expr.Nil{}), do: {:ok, nil, 0, 0}
  defp constant(%Expr.Bool{value: value}), do: {:ok, value, 0, 0}
  defp constant(%Expr.Number{value: value}), do: {:ok, value, 0, 0}
  defp constant(%Expr.String{value: value}), do: {:ok, value, 0, 0}

  # A table is all positional or all named fields: what a value fills one with.
  defp constant(%Expr.Table{fields: [{:record, _, _} | _] = fields}), do: table(:record, fields)
  defp constant(%Expr.Table{fields: fields}), do: table(:list, fields)
  defp constant(_code), do: :error

  defp table(kind, fields) do
    fields
    |> Enum.reduce_while({[], 0, 1}, fn field, {entries, depth, count} ->
      case entry(kind, field) do
        {:ok, entry, inner, parts} -> {:cont, {[entry | entries], max(depth, inner), count + parts + 1}}
        :error -> {:halt, :error}
      end
    end)
    |> case do
      :error -> :error
      {entries, depth, count} -> {:ok, {kind, Enum.reverse(entries)}, depth + 1, count}
    end
  end

  defp entry(:list, {:list, node}), do: constant(node)

  defp entry(:record, {:record, key, value}) do
    with {:ok, key, 0, _} <- constant(key),
         {:ok, value, depth, count} <- constant(value) do
      {:ok, {key, value}, depth, count + 1}
    else
      _ -> :error
    end
  end

  defp entry(_kind, _field), do: :error

  defp compile(kind, ast) do
    fragment = %Fragment{kind: kind, ast: ast}
    limits = %{max_source_bytes: :infinity, max_nesting_depth: :infinity}

    case Fragment.to_chunk(fragment, nil, limits) do
      %Lua.Chunk{prototype: %{source: "template" <> _} = proto} -> {:ok, proto, Fragment.size(fragment)}
      _ -> :error
    end
  rescue
    # What does not compile by itself is compiled once it is filled, and fails then.
    error in [Lua.CompilerException] -> {:error, Exception.message(error)}
    error in [Lua.Fragment.Error] -> {:error, error.reason}
  end

  # The holes whose constant is part of an instruction other than the one that
  # loads it.
  defp folded({op, _dest, {:lua_param, _}}, found) when op in [:load_constant, @op_load_constant], do: found
  defp folded({:lua_param, i}, found), do: [i | found]
  defp folded(%Prototype{} = proto, found), do: proto |> code() |> folded(found)
  defp folded([head | tail], found), do: folded(tail, folded(head, found))
  defp folded(tuple, found) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> folded(found)
  defp folded(map, found) when is_map(map), do: map |> Map.values() |> folded(found)
  defp folded(_other, found), do: found

  defp code(proto), do: [proto.instructions, proto.bytecode, proto.goto_targets, proto.prototypes]

  # Holes that stand where a value goes, each with the path to the node that the
  # value replaces. A hole anywhere else is not found, and `build/2` sees that
  # one is missing.
  defp find(%Expr.Var{name: {:hole, i}}, path, found), do: {:ok, [{i, Enum.reverse(path)} | found]}

  # `(#{x})`: the parentheses go with the hole, as they do when it is filled.
  defp find(%Expr.Paren{inner: %Expr.Var{name: {:hole, i}}}, path, found), do: {:ok, [{i, Enum.reverse(path)} | found]}

  # What is called or assigned to is not a value.
  defp find(%Expr.Call{func: func, args: args}, path, found) do
    if hole?(func), do: :error, else: each([func: func, args: args], path, found)
  end

  defp find(%Statement.CallStmt{call: %Expr.Var{}}, _path, _found), do: :error

  defp find(%Statement.Assign{targets: targets, values: values}, path, found) do
    if Enum.any?(targets, &hole?/1), do: :error, else: each([targets: targets, values: values], path, found)
  end

  # A string key is compiled into the instruction, and named in its errors.
  defp find(%Expr.Index{table: table, key: key}, path, found) do
    if hole?(key), do: :error, else: each([table: table, key: key], path, found)
  end

  defp find(%Expr.Table{fields: fields}, path, found) do
    if Enum.any?(fields, &match?({:record, %Expr.Var{}, _}, &1)) or
         Enum.any?(fields, fn field -> match?({:record, %Expr.Paren{}, _}, field) end),
       do: :error,
       else: each([fields: fields], path, found)
  end

  defp find(%_{} = node, path, found), do: node |> Map.from_struct() |> Map.delete(:meta) |> each(path, found)

  defp find(tuple, path, found) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> Enum.with_index(&{{:elem, &2}, &1}) |> each(path, found)

  defp find(list, path, found) when is_list(list), do: list |> Enum.with_index(&{{:at, &2}, &1}) |> each(path, found)
  defp find(_other, _path, found), do: {:ok, found}

  defp each(children, path, found) do
    Enum.reduce_while(children, {:ok, found}, fn {step, child}, {:ok, found} ->
      case find(child, [step | path], found) do
        :error -> {:halt, :error}
        ok -> {:cont, ok}
      end
    end)
  end

  defp hole?(%Expr.Var{name: {:hole, _}}), do: true
  defp hole?(%Expr.Paren{inner: inner}), do: hole?(inner)
  defp hole?(_), do: false

  defp put_all(ast, paths, node) do
    paths |> Enum.with_index() |> Enum.reduce(ast, fn {path, i}, ast -> put(ast, path, node.(i)) end)
  end

  defp put(_node, [], new), do: new
  defp put(list, [{:at, i} | path], new), do: List.update_at(list, i, &put(&1, path, new))
  defp put(tuple, [{:elem, i} | path], new), do: put_elem(tuple, i, put(elem(tuple, i), path, new))
  defp put(%Block{} = block, [key | path], new), do: %{block | key => put(Map.fetch!(block, key), path, new)}
  defp put(%_{} = node, [key | path], new), do: %{node | key => put(Map.fetch!(node, key), path, new)}

  # Writes the values over the constants that stand for them.
  defp write({op, dest, {:lua_param, i}}, values) when op in [:load_constant, @op_load_constant] do
    case elem(values, i) do
      {kind, _} = spec when kind in [:list, :record] -> {load_table(op), dest, spec}
      value -> {op, dest, value}
    end
  end

  defp write({:lua_param, i}, values), do: elem(values, i)

  defp write(%Prototype{} = proto, values) do
    %{
      proto
      | instructions: write(proto.instructions, values),
        bytecode: write(proto.bytecode, values),
        goto_targets: Map.new(proto.goto_targets, fn {label, target} -> {label, write(target, values)} end),
        prototypes: write(proto.prototypes, values)
    }
  end

  defp write([head | tail], values), do: [write(head, values) | write(tail, values)]

  defp write(tuple, values) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> write(values) |> List.to_tuple()

  defp write(other, _values), do: other

  defp load_table(:load_constant), do: :load_table
  defp load_table(@op_load_constant), do: @op_load_table
end
