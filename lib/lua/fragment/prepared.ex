defmodule Lua.Fragment.Prepared do
  @moduledoc false
  # A `~LUA` template whose holes all take values is compiled once, as its module
  # compiles, with a constant standing for each hole. Filling such a template
  # keeps the values, and running it writes them over the constants, which gives
  # the prototype that compiling the filled template would have given.
  #
  # The values that take this path are `nil`, booleans, numbers and strings:
  # they are constants, and add nothing to a program's depth. Anything else is
  # filled and compiled as every other template is.

  alias Lua.AST.Block
  alias Lua.AST.Expr
  alias Lua.AST.Statement
  alias Lua.Compiler.Prototype
  alias Lua.Fragment
  alias Lua.Fragment.Fill

  @min_integer -0x8000000000000000
  @max_integer 0x7FFFFFFFFFFFFFFF
  @op_load_constant Lua.Compiler.Bytecode.op_load_constant()

  @type t :: %{
          paths: [[term()]],
          proto: Prototype.t(),
          size: map(),
          no_booleans: [non_neg_integer()]
        }

  # What can be prepared of a parsed template, or nil. `paths` leads to each
  # hole's node, in the order of the holes.
  @spec build(map(), pos_integer()) :: t() | nil
  # An expression does not run by itself, so there is nothing to prepare.
  def build(%{kind: :expr}, _holes), do: nil

  def build(%{kind: kind, ast: ast}, holes) do
    with {:ok, found} <- find(ast, [], []),
         paths = found |> Enum.sort() |> Enum.map(&elem(&1, 1)),
         true <- Enum.map(Enum.sort(found), &elem(&1, 0)) == Enum.to_list(0..(holes - 1)),
         {:ok, proto, size} <- compile(kind, put_all(ast, paths, &%Expr.Number{value: {:lua_param, &1}})) do
      # A boolean has an instruction of its own. Where its constant was folded
      # into another instruction, it takes the path that compiles the template.
      %{paths: paths, proto: proto, size: size, no_booleans: proto |> folded([]) |> Enum.uniq()}
    else
      _ -> nil
    end
  end

  # The filled template, as `Lua.Fragment.Fill.fill/2` would give it.
  def fill(%{kind: kind, ast: ast} = template, prepared, holes) do
    if constants?(holes, prepared.no_booleans, 0) do
      values = holes |> Enum.map(&elem(&1, 0)) |> List.to_tuple()
      ast = put_all(ast, prepared.paths, &node_for(elem(values, &1)))
      %Fragment{kind: kind, ast: ast, prepared: {prepared, values}}
    else
      Fill.fill(template, holes)
    end
  end

  # The prototype of a filled template.
  def prototype(%{proto: proto}, values), do: write(proto, values)

  defp constants?([], _no_booleans, _i), do: true

  defp constants?([{value, _} | holes], no_booleans, i),
    do: constant?(value) and not (is_boolean(value) and i in no_booleans) and constants?(holes, no_booleans, i + 1)

  defp constant?(value) when is_nil(value) or is_boolean(value) or is_binary(value) or is_float(value), do: true
  defp constant?(value), do: is_integer(value) and value >= @min_integer and value <= @max_integer

  defp node_for(nil), do: %Expr.Nil{}
  defp node_for(value) when is_boolean(value), do: %Expr.Bool{value: value}
  defp node_for(value) when is_number(value), do: %Expr.Number{value: value}
  defp node_for(value) when is_binary(value), do: %Expr.String{value: value}

  defp compile(kind, ast) do
    fragment = %Fragment{kind: kind, ast: ast}
    limits = %{max_source_bytes: :infinity, max_nesting_depth: :infinity}

    case Fragment.to_chunk(fragment, nil, limits) do
      %Lua.Chunk{prototype: %{source: "template"} = proto} -> {:ok, proto, Fragment.size(fragment)}
      _ -> :error
    end
  rescue
    # What does not compile by itself is compiled once it is filled, and fails then.
    _ in [Lua.CompilerException, Lua.Fragment.Error] -> :error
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
end
