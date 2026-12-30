defmodule Lua.AST.PrettyPrinterRoundTripTest do
  @moduledoc """
  Printed source parses back to the AST it was printed from: every statement
  and expression kind, every operator pairing, every literal, and the comments
  the AST keeps. Positions are the only thing allowed to differ.

  One normalisation applies: a negative number node built in code, without a
  position, prints as a negation, so it compares equal to the negation of its
  positive literal. A node the parser made round-trips exactly, as does the
  smallest integer, which has no positive literal.

  The generators build trees of the shape the parser produces. Parentheses, for
  instance, are a node only around a call or `...`, where they change meaning.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Lua.AST.Builder, only: [chunk: 1, return_stmt: 1]

  alias Lua.AST.Block
  alias Lua.AST.Chunk
  alias Lua.AST.Expr
  alias Lua.AST.Meta
  alias Lua.AST.PrettyPrinter
  alias Lua.AST.Statement
  alias Lua.Parser

  @binops [:or, :and, :lt, :gt, :le, :ge, :ne, :eq, :bor, :bxor, :band, :shl, :shr] ++
            [:concat, :add, :sub, :mul, :div, :floordiv, :mod, :pow]
  @unops [:not, :neg, :len, :bnot]
  @min_integer -0x8000_0000_0000_0000
  @position %{line: 1, column: 1, byte_offset: 0}
  @keywords ~w(and break do else elseif end false for function goto if in local nil not or repeat return then true until while)

  # Drops positions and ids, keeping each comment's type and text.
  defp normalize(%Meta{metadata: metadata}) do
    leading = metadata |> Map.get(:leading_comments, []) |> Enum.map(&{&1.type, &1.text})
    trailing = metadata |> Map.get(:trailing_comment) |> then(&(&1 && {&1.type, &1.text}))
    {leading, trailing}
  end

  defp normalize(%Expr.Number{value: value, meta: meta} = number) do
    if built_negation?(value, meta),
      do: normalize(%Expr.UnOp{op: :neg, operand: %{number | value: -value}}),
      else: normalize_struct(number)
  end

  defp normalize(%_{} = struct), do: normalize_struct(struct)

  defp normalize(map) when is_map(map), do: Map.new(map, fn {k, v} -> {k, normalize(v)} end)
  defp normalize(list) when is_list(list), do: Enum.map(list, &normalize/1)
  defp normalize(tuple) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> normalize() |> List.to_tuple()
  defp normalize(other), do: other

  defp normalize_struct(%module{} = struct) do
    fields = struct |> Map.from_struct() |> Map.new(fn {k, v} -> {k, normalize_field(k, v)} end)
    {module, fields}
  end

  defp built_negation?(_value, %Meta{start: %{}}), do: false
  defp built_negation?(@min_integer, _meta), do: false
  # The printed sign tells -0.0 from 0.0, which `===` does not before OTP 27.
  defp built_negation?(value, _meta), do: value |> to_string() |> String.starts_with?("-")

  defp normalize_field(:meta, nil), do: {[], nil}
  defp normalize_field(_key, value), do: normalize(value)

  defp assert_round_trip(ast, opts \\ []) do
    code = PrettyPrinter.print(ast, opts)
    assert {:ok, reparsed} = Parser.parse(code), code
    assert normalize(reparsed) == normalize(ast), code
  end

  defp assert_source_round_trip(source) do
    assert {:ok, ast} = Parser.parse(source)
    assert_round_trip(ast)
  end

  defp var(name), do: %Expr.Var{name: name}
  defp binop(op, left, right), do: %Expr.BinOp{op: op, left: left, right: right}
  defp unop(op, operand), do: %Expr.UnOp{op: op, operand: operand}
  defp number(value), do: %Expr.Number{value: value}
  # A negative integer as the parser makes it, from a literal that wraps around.
  defp read_number(value), do: %Expr.Number{value: value, meta: %Meta{start: @position}}
  defp print_return(expr), do: PrettyPrinter.print(chunk([return_stmt([expr])]))

  defp assert_expression_round_trip(expr), do: assert_round_trip(chunk([return_stmt([expr])]))

  describe "operators" do
    test "every pair of binary operators, nested on either side" do
      for outer <- @binops, inner <- @binops do
        nested = binop(inner, var("a"), var("b"))
        assert_expression_round_trip(binop(outer, nested, var("c")))
        assert_expression_round_trip(binop(outer, var("c"), nested))
      end
    end

    test "every unary operator over and under every other operator" do
      for unary <- @unops, other <- @binops do
        assert_expression_round_trip(unop(unary, binop(other, var("a"), var("b"))))
        assert_expression_round_trip(binop(other, unop(unary, var("a")), var("b")))
        assert_expression_round_trip(binop(other, var("a"), unop(unary, var("b"))))
      end

      for first <- @unops, second <- @unops, third <- @unops do
        assert_expression_round_trip(unop(first, unop(second, unop(third, var("a")))))
      end
    end

    test "numbers that are not plain decimal literals" do
      values = [-1, -42, -1.5, -0.0, @min_integer, 9_223_372_036_854_775_807, 1.0e308, 5.0e-324, 1.0e22]

      for value <- values, node <- [number(value)] ++ if(is_integer(value), do: [read_number(value)], else: []) do
        assert_expression_round_trip(node)
        assert_expression_round_trip(unop(:neg, node))

        for op <- @binops do
          assert_expression_round_trip(binop(op, node, var("a")))
          assert_expression_round_trip(binop(op, var("a"), node))
        end
      end
    end
  end

  describe "negative numbers" do
    for {name, expr, expected} <- [
          {"an integer", quote(do: number(-42)), "-42"},
          {"a float", quote(do: number(-1.5)), "-1.5"},
          {"negative zero", quote(do: number(-0.0)), "-0.0"},
          {"the smallest integer", quote(do: number(@min_integer)), "0x8000000000000000"},
          {"a base of ^", quote(do: binop(:pow, number(-42), number(2))), "(-42) ^ 2"},
          {"an exponent", quote(do: binop(:pow, number(2), number(-1.5))), "2 ^ (-1.5)"},
          {"after a minus", quote(do: binop(:sub, var("a"), number(-42))), "a - -42"},
          {"under a negation", quote(do: unop(:neg, number(-42))), "- -42"},
          {"beside ..", quote(do: binop(:concat, number(-1), number(-2))), "-1 .. -2"},
          {"indexed", quote(do: %Expr.Property{table: number(-42), field: "x"}), "(-42).x"},
          {"read from source", quote(do: read_number(-42)), "0xFFFFFFFFFFFFFFD6"}
        ] do
      test "prints #{name}" do
        assert print_return(unquote(expr)) == "return #{unquote(expected)}\n"
      end
    end

    test "keep their values when run" do
      for {expr, expected} <- [
            {binop(:pow, number(-2.0), number(2)), 4.0},
            {binop(:sub, number(1), number(-42)), 43},
            {unop(:neg, number(-42)), 42},
            {number(@min_integer), @min_integer}
          ] do
        assert {[^expected], _} = Lua.eval!(Lua.new(), print_return(expr))
      end
    end
  end

  describe "parsed source round-trips" do
    for source <- [
          "return -(a + b)",
          "return (a + b) // c",
          "return not (a == b)",
          "return #(a .. b)",
          "return - -a",
          "return 1 & (2 | 3) ~ 4 << (5 >> 6)",
          ~S|return "a\rb"|,
          ~S|return "\0\1\0012\a\b\f\v\127\255\xc3"|,
          ~S|return {["a\n"] = 1}|,
          "return 0xffffffffffffffff, 0x8000000000000000",
          "function t:m() return self end",
          "function a.b.c:m(x, ...) return ... end",
          "--[==[ ]] ]==]\nreturn 1",
          "--[==[ a]]==]\nreturn 1",
          "--[==[ ]] ]=] ]==]\nreturn 1",
          "x = 1 --[==[ ]] ]==]",
          "return [==[ ]] ]=] ]==]",
          "return [[\nfirst\r\nsecond\n]]",
          "return [=[\n\n\\n \"quoted\"]=]",
          "if a then b() end -- why",
          "local f = function() end -- why",
          "do f() --[[ a ]] end -- b",
          "do --[[ a ]] f() --[[ b ]] ; --[[ c ]] g() end -- d",
          "for i = 1, 2 do ; (f)() end -- why",
          "while a do return end -- why",
          "repeat until a --[[\ntwo lines ]]",
          "do return; end",
          "return -- a\n;",
          "--[=x\nreturn 1",
          "do f() --[[ a ]] end"
        ] do
      test "round-trips #{inspect(source)}" do
        assert_source_round_trip(unquote(source))
      end
    end
  end

  describe "source that needs parentheses around a prefix" do
    for source <- [
          ~S|return ("abc"):upper()|,
          ~S|return ("abc").len|,
          ~S|return ("abc")[1]|,
          ~S|return ("abc")()|,
          ~S|return (1)()|,
          ~S|return (1.5).x|,
          ~S|return (nil).x|,
          ~S|return (true)[1]|,
          ~S|return ({1, 2})[1]|,
          ~S|return ({}):f()|,
          "return (function()\nend)()",
          ~S|return (a .. b):upper()|,
          ~S|return (-a).x|,
          ~S|return (...).x|,
          ~S|("abc"):upper()|,
          ~S|("abc").x = 1|,
          "x = y\n;(\"abc\"):upper()",
          "f()\n;(g or h)()",
          "x = y\n;(\"abc\").field[1] = 2",
          "x = y\n-- why\n;(\"abc\"):upper()"
        ] do
      test "round-trips #{inspect(source)}" do
        {:ok, ast} = Parser.parse(unquote(source))
        assert_round_trip(ast)
      end
    end

    test "prints a method call on a string literal so that it runs" do
      {:ok, ast} = Parser.parse(~S|return ("abc"):upper()|)
      code = PrettyPrinter.print(ast)

      assert code == "return (\"abc\"):upper()\n"
      assert {["ABC"], _} = Lua.eval!(Lua.new(), code)
    end
  end

  describe "what the parser must keep or refuse" do
    for source <- [
          "do return; -- why\nend",
          "do return ; --[[ why ]] end",
          "do return -- why\n; end",
          "do return --[[ before ]] ; -- why\nend"
        ] do
      test "keeps the comment on a bare return in #{inspect(source)}" do
        {:ok, %Chunk{block: %Block{stmts: [%Statement.Do{body: %Block{stmts: [return | _]}}]}}} =
          Parser.parse(unquote(source))

        assert return.meta.metadata.trailing_comment.text =~ "why"
      end
    end

    test "a comment between a bare return and \";\" stays with the return" do
      {:ok, %Chunk{block: %Block{stmts: [statement]}}} = Parser.parse("return -- why\n;")
      assert %{type: :single, text: " why"} = statement.meta.metadata.trailing_comment
    end

    for operator <- ["#", "not"] do
      test "#{operator} is not a binary operator" do
        assert {:error, _} = Parser.parse("return a #{unquote(operator)} b")
      end
    end
  end

  property "any chunk round-trips" do
    check all(stmts <- block(3, true), indent <- member_of([2, 4]), max_runs: 1_000, max_generation_size: 30) do
      assert_round_trip(%Chunk{block: stmts}, indent: indent)
    end
  end

  @tag :slow
  @tag timeout: 600_000
  property "any chunk round-trips, over many more and deeper cases" do
    check all(stmts <- block(4, true), max_runs: 2_000, max_generation_size: 30) do
      assert_round_trip(%Chunk{block: stmts})
    end
  end

  # Generators. `depth` bounds nesting; `varargs?` says whether `...` may appear.
  # Each picks a kind before building its generator, so only that branch is built.

  defp pick(kinds, build), do: bind(member_of(kinds), build)

  defp name, do: member_of(["a", "b", "f", "value", "self", "_", "_1", "End", "goto_", "nil0"])

  defp bytes do
    piece =
      one_of([
        member_of(["\r", "\n", "\r\n", "\t", "\\", "\"", "'", "\0", "\a", "\b", "\f", "\v", "\e", "\d"]),
        member_of(["0", "9", "a", " ", "]]", "]=]", "[[", "--", "\\z", "\\x41", "é", "€", <<0xC3>>, <<0xFF>>]),
        binary(max_length: 3)
      ])

    map(list_of(piece, max_length: 6), &IO.iodata_to_binary/1)
  end

  defp integer_value do
    one_of([non_negative_integer(), member_of([9_223_372_036_854_775_807, -1, -42, @min_integer]), integer()])
  end

  defp float_value do
    one_of([
      member_of([0.0, -0.0, -1.5, 0.5, 1.0, 100.0, 2.5e15, 1.0e22, -1.0e22, 1.0e-7, 1.0e308, 5.0e-324]),
      float()
    ])
  end

  defp leaf(varargs?) do
    kinds = [:nil_lit, :bool, :integer, :float, :string, :var]
    kinds = if varargs?, do: [:vararg, :paren_vararg | kinds], else: kinds

    pick(kinds, fn
      :nil_lit -> constant(%Expr.Nil{})
      :bool -> map(boolean(), &%Expr.Bool{value: &1})
      :integer -> one_of([map(integer_value(), &number/1), map(integer(@min_integer..-1), &read_number/1)])
      :float -> map(float_value(), &number/1)
      :string -> map(bytes(), &%Expr.String{value: &1})
      :var -> map(name(), &var/1)
      :vararg -> constant(%Expr.Vararg{})
      :paren_vararg -> constant(%Expr.Paren{inner: %Expr.Vararg{}})
    end)
  end

  defp expression(0, varargs?), do: leaf(varargs?)

  defp expression(depth, varargs?) do
    kinds = [:leaf, :leaf, :binop, :binop, :unop, :table, :function, :call, :paren_call, :index, :property]

    pick(kinds, fn
      :leaf -> leaf(varargs?)
      :binop -> binop_expression(depth - 1, varargs?)
      :unop -> map({member_of(@unops), expression(depth - 1, varargs?)}, fn {op, e} -> unop(op, e) end)
      :table -> table_expression(depth - 1, varargs?)
      :function -> function_expression(depth - 1)
      :call -> call_expression(depth - 1, varargs?)
      :paren_call -> map(call_expression(depth - 1, varargs?), &%Expr.Paren{inner: &1})
      :index -> index_expression(depth - 1, varargs?)
      :property -> property_expression(depth - 1, varargs?)
    end)
  end

  # What can be called or indexed. The parser never leaves a bare `...` there.
  defp prefix(depth, varargs?) do
    map(expression(depth, varargs?), fn
      %Expr.Vararg{} = vararg -> %Expr.Paren{inner: vararg}
      expr -> expr
    end)
  end

  defp expressions(depth, varargs?, opts), do: list_of(expression(depth, varargs?), opts)

  defp binop_expression(depth, varargs?) do
    map({member_of(@binops), expression(depth, varargs?), expression(depth, varargs?)}, fn {op, l, r} ->
      binop(op, l, r)
    end)
  end

  defp table_expression(depth, varargs?) do
    key =
      one_of([
        map(one_of([name(), member_of(@keywords), constant("a\n"), bytes()]), &%Expr.String{value: &1}),
        expression(depth, varargs?)
      ])

    value = expression(depth, varargs?)

    field =
      one_of([
        map(value, &{:list, &1}),
        map({key, value}, fn {k, v} -> {:record, k, v} end)
      ])

    map(list_of(field, max_length: 3), &%Expr.Table{fields: &1})
  end

  defp parameters do
    map({list_of(name(), max_length: 2), boolean()}, fn
      {names, true} -> {names ++ [:vararg], true}
      {names, false} -> {names, false}
    end)
  end

  # `{params, body}`, with `...` in the body only when the parameters allow it.
  defp function_parts(depth) do
    bind(parameters(), fn {params, varargs?} ->
      map(block(depth, varargs?), &{params, &1})
    end)
  end

  defp function_expression(depth) do
    map(function_parts(depth), fn {params, body} -> %Expr.Function{params: params, body: body} end)
  end

  defp call_expression(depth, varargs?) do
    callee = prefix(depth, varargs?)
    args = expressions(depth, varargs?, max_length: 2)

    one_of([
      map({callee, args}, fn {func, args} -> %Expr.Call{func: func, args: args} end),
      map({callee, name(), args}, fn {object, method, args} ->
        %Expr.MethodCall{object: object, method: method, args: args}
      end)
    ])
  end

  defp index_expression(depth, varargs?) do
    map({prefix(depth, varargs?), expression(depth, varargs?)}, fn {table, key} ->
      %Expr.Index{table: table, key: key}
    end)
  end

  defp property_expression(depth, varargs?) do
    map({prefix(depth, varargs?), name()}, fn {table, field} -> %Expr.Property{table: table, field: field} end)
  end

  defp block(depth, varargs?) do
    map(list_of(statement(depth, varargs?), max_length: 3), &%Block{stmts: return_last(&1)})
  end

  # Nothing may follow a `return` in its block.
  defp return_last(stmts) do
    case Enum.split_while(stmts, &(not match?(%Statement.Return{}, &1))) do
      {before, [return | _]} -> before ++ [return]
      {all, []} -> all
    end
  end

  defp comment do
    piece = member_of(["a", " ", "]", "[", "=", "-", "]]", "]=]", "]==]", "--", "\"", "\t", "é"])
    text = map(list_of(piece, max_length: 6), &Enum.join/1)
    # The parser never gives a "--" comment a leading "["; a long one may span lines.
    single = filter(text, &(not String.starts_with?(&1, "[")))
    lines = map(list_of(one_of([piece, member_of(["\n", "\r\n"])]), max_length: 8), &Enum.join/1)

    one_of([
      map(single, &%{type: :single, text: &1}),
      map(lines, &%{type: :multi, text: &1})
    ])
  end

  defp comments do
    frequency([
      {4, constant({[], nil})},
      {1, tuple({list_of(comment(), max_length: 2), one_of([constant(nil), comment()])})}
    ])
  end

  defp with_comments(statement) do
    map({statement, comments()}, fn {statement, {leading, trailing}} ->
      # A trailing comment means the statement was written on one line, so no
      # comment inside it can run to the end of a line or span two.
      statement = if trailing, do: on_one_line(statement), else: statement
      metadata = %{leading_comments: leading, trailing_comment: trailing}
      %{statement | meta: %Meta{metadata: metadata}}
    end)
  end

  defp on_one_line(%Meta{metadata: %{leading_comments: _} = metadata} = meta) do
    fit = fn %{text: text} -> %{type: :multi, text: String.replace(text, ["\r", "\n"], " ")} end

    %{
      meta
      | metadata: %{
          leading_comments: Enum.map(metadata.leading_comments, fit),
          trailing_comment: metadata.trailing_comment && fit.(metadata.trailing_comment)
        }
    }
  end

  defp on_one_line(%_{} = struct), do: struct |> Map.from_struct() |> Enum.reduce(struct, &put_on_one_line/2)
  defp on_one_line(list) when is_list(list), do: Enum.map(list, &on_one_line/1)
  defp on_one_line(tuple) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> on_one_line() |> List.to_tuple()
  defp on_one_line(other), do: other

  defp put_on_one_line({key, value}, struct), do: Map.put(struct, key, on_one_line(value))

  defp statement(depth, varargs?) do
    simple = [:assign, :local, :call, :return, :break, :goto, :label]
    nested = [:local_function, :function, :if, :while, :repeat, :for_num, :for_in, :do]
    kinds = if depth > 0, do: simple ++ nested, else: simple

    kinds |> pick(&statement(&1, max(depth - 1, 0), varargs?)) |> with_comments()
  end

  defp target(depth, varargs?) do
    one_of([map(name(), &var/1), property_expression(depth, varargs?), index_expression(depth, varargs?)])
  end

  defp statement(:assign, depth, varargs?) do
    targets = list_of(target(depth, varargs?), min_length: 1, max_length: 2)
    values = expressions(depth, varargs?, min_length: 1, max_length: 2)
    map({targets, values}, fn {t, v} -> %Statement.Assign{targets: t, values: v} end)
  end

  defp statement(:local, depth, varargs?) do
    names = list_of(name(), min_length: 1, max_length: 2)
    values = expressions(depth, varargs?, max_length: 2)
    map({names, values}, fn {n, v} -> %Statement.Local{names: n, values: v} end)
  end

  defp statement(:call, depth, varargs?) do
    map(call_expression(depth, varargs?), &%Statement.CallStmt{call: &1})
  end

  defp statement(:return, depth, varargs?) do
    map(expressions(depth, varargs?, max_length: 2), &%Statement.Return{values: &1})
  end

  # The parser refuses `break` outside a loop, so each one comes inside its own.
  defp statement(:break, _depth, _varargs?) do
    map(with_comments(constant(%Statement.Break{})), fn break ->
      %Statement.While{condition: var("x"), body: %Block{stmts: [break]}}
    end)
  end

  defp statement(:goto, _depth, _varargs?), do: map(name(), &%Statement.Goto{label: &1})
  defp statement(:label, _depth, _varargs?), do: map(name(), &%Statement.Label{name: &1})

  defp statement(:local_function, depth, _varargs?) do
    map({name(), function_parts(depth)}, fn {n, {params, body}} ->
      %Statement.LocalFunc{name: n, params: params, body: body}
    end)
  end

  defp statement(:function, depth, _varargs?) do
    path = list_of(name(), min_length: 1, max_length: 3)

    map({path, boolean(), name(), function_parts(depth)}, fn {path, method?, method, {params, body}} ->
      path = if method?, do: path ++ [method], else: path
      %Statement.FuncDecl{name: path, params: params, body: body, is_method: method?}
    end)
  end

  defp statement(:if, depth, varargs?) do
    condition = expression(depth, varargs?)
    body = block(depth, varargs?)
    elseifs = list_of(tuple({condition, body}), max_length: 2)

    map({condition, body, elseifs, one_of([constant(nil), body])}, fn {c, b, elseifs, else_block} ->
      %Statement.If{condition: c, then_block: b, elseifs: elseifs, else_block: else_block}
    end)
  end

  defp statement(:while, depth, varargs?) do
    map({expression(depth, varargs?), block(depth, varargs?)}, fn {c, b} ->
      %Statement.While{condition: c, body: b}
    end)
  end

  defp statement(:repeat, depth, varargs?) do
    map({block(depth, varargs?), expression(depth, varargs?)}, fn {b, c} ->
      %Statement.Repeat{body: b, condition: c}
    end)
  end

  defp statement(:for_num, depth, varargs?) do
    bound = expression(depth, varargs?)
    step = one_of([constant(nil), bound])

    map({name(), bound, bound, step, block(depth, varargs?)}, fn {var, start, limit, step, body} ->
      %Statement.ForNum{var: var, start: start, limit: limit, step: step, body: body}
    end)
  end

  defp statement(:for_in, depth, varargs?) do
    vars = list_of(name(), min_length: 1, max_length: 3)
    iterators = expressions(depth, varargs?, min_length: 1, max_length: 2)

    map({vars, iterators, block(depth, varargs?)}, fn {vars, iterators, body} ->
      %Statement.ForIn{vars: vars, iterators: iterators, body: body}
    end)
  end

  defp statement(:do, depth, varargs?) do
    map(block(depth, varargs?), &%Statement.Do{body: &1})
  end
end
