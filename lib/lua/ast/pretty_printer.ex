defmodule Lua.AST.PrettyPrinter do
  @moduledoc """
  Converts AST back to Lua source code.

  Produces readable, properly indented Lua code from AST structures.
  Useful for:
  - Round-trip testing (parse → print → parse)
  - Debugging AST transformations
  - Code generation

  ## Examples

      ast = Parser.parse("local x = 2 + 2")
      code = PrettyPrinter.print(ast)
      # => "local x = 2 + 2\\n"

      # With custom indentation
      PrettyPrinter.print(ast, indent: 4)
  """

  alias Lua.AST.Block
  alias Lua.AST.Chunk
  alias Lua.AST.Expr
  alias Lua.AST.Meta
  alias Lua.AST.Statement
  alias Lua.Lexer

  @type ast_node ::
          Chunk.t()
          | Block.t()
          | Expr.t()
          | Statement.t()

  @type opts :: [
          indent: pos_integer()
        ]

  @min_integer -0x8000_0000_0000_0000

  # A table or a call longer than this is written with a field or an argument to
  # a line.
  @width 80

  # Lines are indented no further than this many levels, so that the text of a
  # deeply nested tree grows with the tree and not with the square of it. No
  # program a parser takes by default nests so far.
  @max_indent 200

  @statements [
    Statement.Assign,
    Statement.Local,
    Statement.LocalFunc,
    Statement.FuncDecl,
    Statement.CallStmt,
    Statement.If,
    Statement.While,
    Statement.Repeat,
    Statement.ForNum,
    Statement.ForIn,
    Statement.Do,
    Statement.Return,
    Statement.Break,
    Statement.Goto,
    Statement.Label
  ]

  @doc """
  Converts an AST node to Lua source code.

  ## Options

  - `:indent` - Number of spaces per indentation level (default: 2)

  ## Examples

      PrettyPrinter.print(ast)
      PrettyPrinter.print(ast, indent: 4)
  """
  @spec print(ast_node, opts) :: String.t()
  def print(node, opts \\ []) do
    indent_size = Keyword.get(opts, :indent, 2)
    node |> do_print(0, indent_size) |> iodata() |> IO.iodata_to_binary()
  end

  # Chunk
  defp do_print(%Chunk{block: block}, level, indent_size) do
    do_print(block, level, indent_size)
  end

  # Block
  defp do_print(%Block{} = block, level, indent_size) do
    print_block_body(block, level, indent_size)
  end

  # Expressions

  defp do_print(%Expr.Nil{}, _level, _indent_size), do: "nil"
  defp do_print(%Expr.Bool{value: true}, _level, _indent_size), do: "true"
  defp do_print(%Expr.Bool{value: false}, _level, _indent_size), do: "false"

  defp do_print(%Expr.Number{} = number, _level, _indent_size), do: format_number(number)

  defp do_print(%Expr.String{value: s}, _level, _indent_size), do: [?", escape_string(s, ""), ?"]

  defp do_print(%Expr.Vararg{}, _level, _indent_size), do: "..."

  defp do_print(%Expr.Paren{inner: inner}, level, indent_size) do
    [?(, do_print(inner, level, indent_size), ?)]
  end

  defp do_print(%Expr.Var{name: name}, _level, _indent_size), do: name

  defp do_print(%Expr.BinOp{op: op, left: left, right: right}, level, indent_size) do
    left_str = print_expr_with_parens(left, op, :left, level, indent_size)
    right_str = print_expr_with_parens(right, op, :right, level, indent_size)
    op_str = format_binop(op)

    [left_str, " ", op_str, " ", right_str]
  end

  defp do_print(%Expr.UnOp{op: op, operand: operand}, level, indent_size) do
    operand_str = do_print(operand, level, indent_size)

    case operand do
      %Expr.BinOp{} -> [format_unop(op), ?(, operand_str, ?)]
      _ -> join_unop(format_unop(op), operand_str)
    end
  end

  defp do_print(%Expr.Table{fields: fields, meta: meta}, level, indent_size) do
    comments = meta && meta.metadata[:field_comments]

    if fields == [] and is_nil(comments) do
      "{}"
    else
      field_strs =
        Enum.map(fields, fn
          {:list, value} ->
            do_print(value, level + 1, indent_size)

          {:record, key, value} ->
            key_str = format_table_key(key, level + 1, indent_size)
            value_str = do_print(value, level + 1, indent_size)
            [key_str, " = ", value_str]
        end)

      if comments do
        print_commented_fields(Enum.zip(field_strs, comments), meta.metadata.dangling_comments, level, indent_size)
      else
        print_fields(field_strs, level, indent_size)
      end
    end
  end

  defp do_print(%Expr.Call{func: func, args: args}, level, indent_size) do
    print_call(print_prefix(func, level, indent_size), args, level, indent_size)
  end

  defp do_print(%Expr.MethodCall{object: obj, method: method, args: args}, level, indent_size) do
    print_call([print_prefix(obj, level, indent_size), ?:, method], args, level, indent_size)
  end

  defp do_print(%Expr.Index{table: table, key: key}, level, indent_size) do
    table_str = print_prefix(table, level, indent_size)
    key_str = do_print(key, level, indent_size)

    [table_str, ?[, key_str, ?]]
  end

  defp do_print(%Expr.Property{table: table, field: field}, level, indent_size) do
    table_str = print_prefix(table, level, indent_size)
    [table_str, ?., field]
  end

  defp do_print(%Expr.Function{params: params, body: body}, level, indent_size) do
    params_str =
      Enum.map_intersperse(params, ", ", fn
        :vararg -> "..."
        name -> name
      end)

    body_str = print_block_body(body, level + 1, indent_size)

    ["function(", params_str, ?), nl(indent_size), body_str, indent(level, indent_size), "end"]
  end

  # Statements

  defp do_print(%module{} = stmt, level, indent_size) when module in @statements do
    print_with_comments(stmt, level, indent_size, &print_statement(stmt, level, &1))
  end

  defp print_statement(%Statement.Assign{targets: targets, values: values}, level, indent_size) do
    targets_str = Enum.map_intersperse(targets, ", ", &do_print(&1, level, indent_size))
    values_str = Enum.map_intersperse(values, ", ", &do_print(&1, level, indent_size))

    [indent(level, indent_size), targets_str, " = ", values_str]
  end

  defp print_statement(%Statement.Local{names: names, values: values}, level, indent_size) do
    names_str = Enum.intersperse(names, ", ")

    if values && values != [] do
      values_str = Enum.map_intersperse(values, ", ", &do_print(&1, level, indent_size))
      [indent(level, indent_size), "local ", names_str, " = ", values_str]
    else
      [indent(level, indent_size), "local ", names_str]
    end
  end

  defp print_statement(%Statement.LocalFunc{name: name, params: params, body: body}, level, indent_size) do
    params_str =
      Enum.map_intersperse(params, ", ", fn
        :vararg -> "..."
        name -> name
      end)

    body_str = print_block_body(body, level + 1, indent_size)

    [
      indent(level, indent_size),
      "local function ",
      name,
      ?(,
      params_str,
      ?),
      nl(indent_size),
      body_str,
      indent(level, indent_size),
      "end"
    ]
  end

  defp print_statement(
         %Statement.FuncDecl{name: name, params: params, body: body, is_method: is_method},
         level,
         indent_size
       ) do
    params_str =
      Enum.map_intersperse(params, ", ", fn
        :vararg -> "..."
        param_name -> param_name
      end)

    body_str = print_block_body(body, level + 1, indent_size)

    [
      indent(level, indent_size),
      "function ",
      format_func_name(name, is_method),
      ?(,
      params_str,
      ?),
      nl(indent_size),
      body_str,
      indent(level, indent_size),
      "end"
    ]
  end

  defp print_statement(%Statement.CallStmt{call: call}, level, indent_size) do
    [indent(level, indent_size), do_print(call, level, indent_size)]
  end

  defp print_statement(
         %Statement.If{condition: cond, then_block: then_block, elseifs: elseifs, else_block: else_block},
         level,
         indent_size
       ) do
    cond_str = do_print(cond, level, indent_size)
    then_str = print_block_body(then_block, level + 1, indent_size)

    elseif_strs =
      Enum.map(elseifs, fn {c, b} ->
        c_str = do_print(c, level, indent_size)
        b_str = print_block_body(b, level + 1, indent_size)
        [indent(level, indent_size), "elseif ", c_str, " then", nl(indent_size), b_str]
      end)

    else_str =
      if else_block do
        b_str = print_block_body(else_block, level + 1, indent_size)
        [indent(level, indent_size), "else", nl(indent_size), b_str]
      end

    [
      indent(level, indent_size),
      "if ",
      cond_str,
      " then",
      nl(indent_size),
      then_str,
      elseif_strs,
      else_str || [],
      indent(level, indent_size),
      "end"
    ]
  end

  defp print_statement(%Statement.While{condition: cond, body: body}, level, indent_size) do
    cond_str = do_print(cond, level, indent_size)
    body_str = print_block_body(body, level + 1, indent_size)

    [
      indent(level, indent_size),
      "while ",
      cond_str,
      " do",
      nl(indent_size),
      body_str,
      indent(level, indent_size),
      "end"
    ]
  end

  defp print_statement(%Statement.Repeat{body: body, condition: cond}, level, indent_size) do
    body_str = print_block_body(body, level + 1, indent_size)
    cond_str = do_print(cond, level, indent_size)

    [indent(level, indent_size), "repeat", nl(indent_size), body_str, indent(level, indent_size), "until ", cond_str]
  end

  defp print_statement(
         %Statement.ForNum{var: var, start: start, limit: limit, step: step, body: body},
         level,
         indent_size
       ) do
    start_str = do_print(start, level, indent_size)
    limit_str = do_print(limit, level, indent_size)
    body_str = print_block_body(body, level + 1, indent_size)

    step_str =
      if step do
        [", ", do_print(step, level, indent_size)]
      else
        []
      end

    [
      indent(level, indent_size),
      "for ",
      var,
      " = ",
      start_str,
      ", ",
      limit_str,
      step_str,
      " do",
      nl(indent_size),
      body_str,
      indent(level, indent_size),
      "end"
    ]
  end

  defp print_statement(%Statement.ForIn{vars: vars, iterators: iterators, body: body}, level, indent_size) do
    vars_str = Enum.intersperse(vars, ", ")
    iterators_str = Enum.map_intersperse(iterators, ", ", &do_print(&1, level, indent_size))
    body_str = print_block_body(body, level + 1, indent_size)

    [
      indent(level, indent_size),
      "for ",
      vars_str,
      " in ",
      iterators_str,
      " do",
      nl(indent_size),
      body_str,
      indent(level, indent_size),
      "end"
    ]
  end

  defp print_statement(%Statement.Do{body: body}, level, indent_size) do
    body_str = print_block_body(body, level + 1, indent_size)

    [indent(level, indent_size), "do", nl(indent_size), body_str, indent(level, indent_size), "end"]
  end

  defp print_statement(%Statement.Return{values: values}, level, indent_size) do
    if values == [] do
      [indent(level, indent_size), "return"]
    else
      values_str = Enum.map_intersperse(values, ", ", &do_print(&1, level, indent_size))
      [indent(level, indent_size), "return ", values_str]
    end
  end

  defp print_statement(%Statement.Break{}, level, indent_size) do
    [indent(level, indent_size), "break"]
  end

  defp print_statement(%Statement.Goto{label: label}, level, indent_size) do
    [indent(level, indent_size), "goto ", label]
  end

  defp print_statement(%Statement.Label{name: name}, level, indent_size) do
    [indent(level, indent_size), "::", name, "::"]
  end

  # Helpers

  # `indent_size` is `:inline` while a statement is printed on one line.
  # A table that does not fit on a line, or holds a function, is written with a
  # field to a line.
  defp print_fields(fields, level, indent_size) do
    one_line = [?{, Enum.intersperse(fields, ", "), ?}]

    if is_integer(indent_size) and indent_size > 0 and not fits?(one_line, @width - level * indent_size) do
      inner = indent(level + 1, indent_size)

      ["{\n", Enum.map_intersperse(fields, ",\n", &[inner, &1]), ?\n, indent(level, indent_size), ?}]
    else
      one_line
    end
  end

  defp print_commented_fields(fields, dangling, level, indent_size) do
    inner = indent(level + 1, indent_size)
    position = if indent_size == :inline, do: :inline, else: :end_of_line
    own_lines = fn comments -> Enum.map(comments, &[inner, format_comment(&1, position)]) end
    last = length(fields) - 1

    lines =
      fields
      |> Enum.with_index()
      |> Enum.flat_map(fn {{field, %{before: before, after: trailing}}, i} ->
        separator = if i == last, do: "", else: ","
        own_lines.(before) ++ [[inner, field, separator, print_trailing(trailing, position)]]
      end)

    [
      ?{,
      nl(indent_size),
      Enum.intersperse(lines ++ own_lines.(dangling), nl(indent_size)),
      nl(indent_size),
      indent(level, indent_size),
      ?}
    ]
  end

  # Only the last comment on a line can be one which runs to the end of it.
  defp print_trailing([], _position), do: ""

  defp print_trailing(comments, position) do
    {before, [last]} = Enum.split(comments, -1)
    ["  ", Enum.map(before, &[format_comment(&1, :inline), " "]), format_comment(last, position)]
  end

  # A call with several arguments which do not fit on a line has one to a line.
  # One holding a function or a wrapped table already reads as several lines.
  #
  # A call is returned with the summary of its text, `{:printed, iodata, width,
  # broken?}`, so that what holds it need not read it again: asking at every call
  # of a chain would otherwise read the chain once for each.
  defp print_call(prefix, args, level, indent_size) do
    printed = Enum.map(args, &do_print(&1, level, indent_size))
    one_line = [prefix, ?(, Enum.intersperse(printed, ", "), ?)]

    if is_integer(indent_size) and indent_size > 0 do
      {width, broken?} = summary(one_line, {0, false})

      if match?([_, _ | _], printed) and not broken? and width > @width - level * indent_size do
        inner = indent(level + 1, indent_size)

        wrapped = [
          prefix,
          "(\n",
          Enum.map_intersperse(args, ",\n", &[inner, do_print(&1, level + 1, indent_size)]),
          ?\n,
          indent(level, indent_size),
          ?)
        ]

        {:printed, wrapped, 0, true}
      else
        {:printed, one_line, width, broken?}
      end
    else
      one_line
    end
  end

  # How many characters `text` has, counted no further than past the width of a
  # line, and whether it holds a line break.
  defp summary([head | tail], acc), do: summary(tail, summary(head, acc))
  defp summary([], acc), do: acc
  defp summary({:printed, _, more, inner?}, {width, broken?}), do: {wider(width, more), broken? or inner?}
  defp summary(?\n, {width, _broken?}), do: {width, true}
  defp summary(char, {width, broken?}) when is_integer(char), do: {wider(width, 1), broken?}

  defp summary(text, {width, broken?}) do
    # A character is at most four bytes, so a longer binary need not be counted.
    more = if byte_size(text) > 4 * @width, do: @width + 1, else: String.length(text)
    {wider(width, more), broken? or multiline?(text)}
  end

  defp wider(width, more), do: min(width + more, @width + 1)

  # The text without the summaries.
  defp iodata([head | tail]), do: [iodata(head) | iodata(tail)]
  defp iodata({:printed, text, _, _}), do: iodata(text)
  defp iodata(text), do: text

  defp indent(_level, :inline), do: ""
  defp indent(level, indent_size), do: String.duplicate(" ", min(level, @max_indent) * indent_size)

  # Whether `text` is one line of no more than `width` characters. It reads no
  # further than it takes to tell, so asking at every level of a tree does not
  # read the tree once for each.
  defp fits?(text, width), do: room(text, width) >= 0

  # What is left of `width` after `text`, or -1 if it does not fit.
  defp room(_text, left) when left < 0, do: -1
  defp room([head | tail], left), do: room(tail, room(head, left))
  defp room([], left), do: left
  defp room({:printed, _, width, broken?}, left), do: if(broken? or width > left, do: -1, else: left - width)
  defp room(char, left) when is_integer(char), do: if(char == ?\n, do: -1, else: left - 1)

  defp room(text, left) do
    # A character is at most four bytes, so a longer binary need not be counted.
    if byte_size(text) > 4 * left or multiline?(text), do: -1, else: max(left - String.length(text), -1)
  end

  defp multiline?(text), do: :binary.match(text, "\n") != :nomatch

  defp nl(:inline), do: " "
  defp nl(_indent_size), do: "\n"

  # On one line, the space keeps the words around an empty block apart.
  defp print_block_body(%Block{stmts: []}, _level, :inline), do: " "
  defp print_block_body(%Block{stmts: []}, _level, _indent_size), do: ""

  defp print_block_body(%Block{stmts: [first | rest]}, level, indent_size) do
    {following, _last} =
      Enum.map_reduce(rest, first, fn stmt, previous ->
        {print_following_stmt(stmt, previous, level, indent_size), stmt}
      end)

    [Enum.intersperse([do_print(first, level, indent_size) | following], nl(indent_size)), nl(indent_size)]
  end

  # A ";" separates two statements that would otherwise be read differently:
  #
  #   * one that opens with "(" would be a call on the expression ending the
  #     statement before it;
  #   * anything after a bare `return` would be read as the returned value;
  #   * on one line, a leading comment would become the trailing comment of the
  #     statement before it.
  #
  # The ";" goes ahead of any leading comments, which the parser drops if a ";"
  # follows them.
  defp print_following_stmt(stmt, previous, level, indent_size) do
    printed = do_print(stmt, level, indent_size)

    printed =
      if needs_separator?(stmt, previous, indent_size) do
        [indent(level, indent_size), ?;, nl(indent_size), printed]
      else
        printed
      end

    # A blank line between the statements of two labelled steps.
    if is_integer(indent_size) and step(stmt) != step(previous), do: [nl(indent_size), printed], else: printed
  end

  defp step(%{meta: %{start: %{label: label}}}), do: label
  defp step(_stmt), do: nil

  defp needs_separator?(_stmt, %Statement.Return{values: []}, _indent_size), do: true

  defp needs_separator?(stmt, _previous, :inline), do: opens_with_paren?(stmt) or leading_comments(stmt.meta) != []

  defp needs_separator?(stmt, _previous, _indent_size), do: opens_with_paren?(stmt)

  defp opens_with_paren?(%Statement.CallStmt{call: call}), do: opens_with_paren?(call)
  defp opens_with_paren?(%Statement.Assign{targets: [target | _]}), do: opens_with_paren?(target)
  defp opens_with_paren?(%Expr.Call{func: func}), do: prefix_opens_with_paren?(func)
  defp opens_with_paren?(%Expr.MethodCall{object: object}), do: prefix_opens_with_paren?(object)
  defp opens_with_paren?(%Expr.Index{table: table}), do: prefix_opens_with_paren?(table)
  defp opens_with_paren?(%Expr.Property{table: table}), do: prefix_opens_with_paren?(table)
  defp opens_with_paren?(_node), do: false

  defp prefix_opens_with_paren?(%Expr.Paren{}), do: true
  defp prefix_opens_with_paren?(expr), do: not prefix_expression?(expr) or opens_with_paren?(expr)

  # Lua 5.3 §3.4.10: calls, indexing and method calls apply only to a name or
  # a parenthesised expression, and to what those suffixes produce.
  defp prefix_expression?(%struct{}) do
    struct in [Expr.Var, Expr.Paren, Expr.Call, Expr.MethodCall, Expr.Index, Expr.Property]
  end

  defp print_prefix(expr, level, indent_size) do
    if prefix_expression?(expr) do
      do_print(expr, level, indent_size)
    else
      [?(, do_print(expr, level, indent_size), ?)]
    end
  end

  # Add parentheses when needed for operator precedence
  defp print_expr_with_parens(expr, parent_op, position, level, indent_size) do
    expr_str = do_print(expr, level, indent_size)

    if needs_parens?(expr, parent_op, position) do
      [?(, expr_str, ?)]
    else
      expr_str
    end
  end

  # Determine if parentheses are needed based on precedence
  defp needs_parens?(%Expr.BinOp{op: child_op}, parent_op, position) do
    parent_prec = binop_precedence(parent_op)
    child_prec = binop_precedence(child_op)

    cond do
      # Lower precedence always needs parens
      child_prec < parent_prec -> true
      # Same precedence needs parens if associativity doesn't match
      child_prec == parent_prec -> needs_parens_same_prec?(parent_op, position)
      # Higher precedence never needs parens
      true -> false
    end
  end

  # -2^3 is -(2^3), so (-2)^3 needs its parentheses
  defp needs_parens?(%Expr.UnOp{}, :pow, _position), do: true
  # A number printed with a minus sign binds like a negation.
  defp needs_parens?(%Expr.Number{} = number, :pow, _position), do: String.starts_with?(format_number(number), "-")
  defp needs_parens?(_expr, _parent_op, _position), do: false

  defp needs_parens_same_prec?(op, position) do
    # Right-associative operators need parens on the left
    # Left-associative operators need parens on the right
    case {is_right_assoc?(op), position} do
      {true, :left} -> true
      {false, :right} -> true
      _ -> false
    end
  end

  defp is_right_assoc?(op) do
    op in [:concat, :pow]
  end

  # Lua 5.3 §3.4.8, lowest first. Unary operators sit at 11, below `^`.
  defp binop_precedence(op) when op in [:or], do: 1
  defp binop_precedence(:and), do: 2
  defp binop_precedence(op) when op in [:lt, :gt, :le, :ge, :ne, :eq], do: 3
  defp binop_precedence(:bor), do: 4
  defp binop_precedence(:bxor), do: 5
  defp binop_precedence(:band), do: 6
  defp binop_precedence(op) when op in [:shl, :shr], do: 7
  defp binop_precedence(:concat), do: 8
  defp binop_precedence(op) when op in [:add, :sub], do: 9
  defp binop_precedence(op) when op in [:mul, :div, :floordiv, :floor_div, :mod], do: 10
  defp binop_precedence(:pow), do: 12

  # `- -a` needs the space: `--a` is a comment.
  defp join_unop("-", operand), do: [if(first_byte(operand) == ?-, do: "- ", else: "-"), operand]
  defp join_unop(op, operand), do: [op, operand]

  defp first_byte([head | tail]), do: first_byte(head) || first_byte(tail)
  defp first_byte([]), do: nil
  defp first_byte({:printed, text, _, _}), do: first_byte(text)
  defp first_byte(char) when is_integer(char), do: char
  defp first_byte(<<byte, _::binary>>), do: byte
  defp first_byte(""), do: nil

  # The parser gets a negative integer only from a hexadecimal literal that wraps
  # around, so a node it read is printed that way and keeps its shape. A node
  # built in code, which has no position, reads better as a negation. The
  # smallest integer has no positive literal to negate, so it is always
  # hexadecimal. The float atoms have no literal: `1e9999` reads back as `:inf`.
  defp format_number(%Expr.Number{value: :inf}), do: "1e9999"
  defp format_number(%Expr.Number{value: :neg_inf}), do: "-1e9999"
  defp format_number(%Expr.Number{value: :nan}), do: "(0/0)"
  defp format_number(%Expr.Number{value: n, meta: %Meta{start: %{}}}) when is_integer(n) and n < 0, do: format_hex(n)
  defp format_number(%Expr.Number{value: @min_integer}), do: format_hex(@min_integer)
  defp format_number(%Expr.Number{value: n}) when is_integer(n), do: Integer.to_string(n)
  defp format_number(%Expr.Number{value: n}), do: Float.to_string(n)

  defp format_hex(n), do: "0x" <> Integer.to_string(n + 0x1_0000_0000_0000_0000, 16)

  # Control bytes and bytes that are not UTF-8 are written as three-digit
  # decimal escapes, so that a digit following one is not read as part of it.
  defp escape_string(<<>>, acc), do: acc
  defp escape_string(<<?\\, rest::binary>>, acc), do: escape_string(rest, acc <> "\\\\")
  defp escape_string(<<?", rest::binary>>, acc), do: escape_string(rest, acc <> "\\\"")
  defp escape_string(<<?\n, rest::binary>>, acc), do: escape_string(rest, acc <> "\\n")
  defp escape_string(<<?\r, rest::binary>>, acc), do: escape_string(rest, acc <> "\\r")
  defp escape_string(<<?\t, rest::binary>>, acc), do: escape_string(rest, acc <> "\\t")

  defp escape_string(<<char::utf8, rest::binary>>, acc) when char >= 0x20 and char != 0x7F,
    do: escape_string(rest, <<acc::binary, char::utf8>>)

  defp escape_string(<<byte, rest::binary>>, acc) do
    digits = byte |> Integer.to_string() |> String.pad_leading(3, "0")
    escape_string(rest, <<acc::binary, ?\\, digits::binary>>)
  end

  defp format_binop(op) do
    case op do
      :add -> "+"
      :sub -> "-"
      :mul -> "*"
      :div -> "/"
      :floor_div -> "//"
      :floordiv -> "//"
      :mod -> "%"
      :pow -> "^"
      :concat -> ".."
      :eq -> "=="
      :ne -> "~="
      :lt -> "<"
      :gt -> ">"
      :le -> "<="
      :ge -> ">="
      :and -> "and"
      :or -> "or"
      :band -> "&"
      :bor -> "|"
      :bxor -> "~"
      :shl -> "<<"
      :shr -> ">>"
      _ -> "<?>"
    end
  end

  defp format_unop(op) do
    case op do
      :not -> "not "
      :neg -> "-"
      :len -> "#"
      :bnot -> "~"
      _ -> "<?>"
    end
  end

  defp format_table_key(key, level, indent_size) do
    case key do
      %Expr.String{value: s} ->
        # If it's a valid identifier, use shorthand
        if Lexer.name?(s) do
          s
        else
          [?[, do_print(key, level, indent_size), ?]]
        end

      _ ->
        [?[, do_print(key, level, indent_size), ?]]
    end
  end

  defp format_func_name(name, _method?) when is_binary(name), do: name

  defp format_func_name(parts, true) when is_list(parts) do
    {path, [method]} = Enum.split(parts, -1)
    "#{Enum.join(path, ".")}:#{method}"
  end

  defp format_func_name(parts, _method?), do: Enum.join(parts, ".")

  # Comment printing helpers

  # The parser reads a comment as trailing when it follows a statement on the
  # line the statement starts on, so such a statement is printed on one line.
  defp print_with_comments(stmt, level, indent_size, stmt_printer) do
    leading =
      stmt.meta
      |> leading_comments()
      |> Enum.map(&[indent(level, indent_size), format_comment(&1, indent_size), nl(indent_size)])

    case trailing_comment(stmt.meta) do
      nil ->
        [leading, stmt_printer.(indent_size)]

      comment ->
        # Inside another one-line statement, code still follows this comment.
        position = if indent_size == :inline, do: :inline, else: :end_of_line

        [leading, indent(level, indent_size), stmt_printer.(:inline), "  ", format_comment(comment, position)]
    end
  end

  defp leading_comments(nil), do: []
  defp leading_comments(meta), do: Map.get(meta.metadata, :leading_comments, [])

  defp trailing_comment(nil), do: nil
  defp trailing_comment(meta), do: Map.get(meta.metadata, :trailing_comment)

  # A "--" comment runs to the end of the line, so it takes the long form when
  # code follows it on the same line, or when its text could not be one: the
  # lexer reads "--[" as the start of a long comment or drops the "[".
  defp format_comment(%{type: :single, text: text}, position) do
    if position == :inline or String.contains?(text, ["\n", "\r"]) or String.starts_with?(text, "[") do
      long_comment(text, 0)
    else
      "--" <> text
    end
  end

  defp format_comment(%{type: :multi, text: text}, _position), do: long_comment(text, 0)

  # Uses the lowest level whose closing bracket first occurs where the comment
  # is meant to end. A level is taken if the text holds "]", that many "=" and
  # then "]" or its own end. The text is read once, whatever it holds.
  defp long_comment(text, level) do
    taken =
      text
      |> :binary.split("]", [:global])
      |> tl()
      |> Enum.filter(&(&1 == String.duplicate("=", byte_size(&1))))
      |> MapSet.new(&byte_size/1)

    free = level |> Stream.iterate(&(&1 + 1)) |> Enum.find(&(not MapSet.member?(taken, &1)))
    equals = String.duplicate("=", free)

    "--[" <> equals <> "[" <> text <> "]" <> equals <> "]"
  end
end
