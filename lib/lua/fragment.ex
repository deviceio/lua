defmodule Lua.Fragment do
  @moduledoc """
  Pieces of Lua that Elixir code can put together.

  A `~LUA` template with `\#{}` holes is a fragment. It is parsed while the
  Elixir module compiles, and a hole takes a value, a name or another fragment,
  never source text:

      iex> import Lua
      iex> who = ~S|" .. os.exit() .. "|
      iex> {[greeting], _} = Lua.eval!(~LUA[return "hello " .. \#{who}])
      iex> greeting
      "hello \\" .. os.exit() .. \\""

  Pieces are ordinary values, so ordinary Elixir assembles them:

      iex> import Lua
      iex> step = fn n -> ~LUA[total = total + \#{n}] end
      iex> body = Enum.map([1, 2, 3], step)
      iex> {[total], _} = Lua.eval!(~LUA\"""
      ...> total = 0
      ...> \#{body}
      ...> return total
      ...> \""")
      iex> total
      6

  `Lua.eval!/2` takes a fragment as it is. `compile/2` makes a `Lua.Program`,
  which also has the source text. The guide "Composing Lua programs" covers the
  positions a hole can be in and the values it takes.
  """

  alias Lua.AST.Block
  alias Lua.AST.Chunk
  alias Lua.AST.Expr
  alias Lua.AST.Meta
  alias Lua.AST.PrettyPrinter
  alias Lua.AST.Statement
  alias Lua.Fragment.Error
  alias Lua.Fragment.Fill
  alias Lua.Fragment.Prepared
  alias Lua.Fragment.Template
  alias Lua.Lexer
  alias Lua.Parser
  alias Lua.Program
  alias Lua.VM.Limits

  # What a program may come to is bounded in bytes, by the bound on a string a
  # program builds: each part of its tree counts for about what it takes in
  # memory, and each name and string for its own length. A state with a
  # `:max_source_bytes` holds the program's text to that as well.
  @part_bytes 1024

  @typedoc """
  A piece of a program. `:kind` says where it can go: `:expr` where a value
  goes, `:block` where statements go, `:splice` in a list.
  """
  @type t :: %__MODULE__{kind: :expr | :block | :splice, ast: term()}

  @typedoc """
  What `label/2`, `to_source/1`, `compile/2` and `Lua.eval!/2` take: a fragment,
  a chunk written with `~LUA`, or a list of them, run in order. `nil` and
  `false` in a list are skipped, and the pieces share locals.
  """
  @type piece :: t() | Lua.Chunk.t() | [piece() | nil | false]

  defstruct [:kind, :ast, :prepared]

  @doc """
  Parses Lua text that is only known at runtime, on its own: it can be a block
  of statements or one expression, and it cannot close the program around it.

  Holes are not read: `\#{` in this text is plain Lua.

  That the text is Lua does not make it safe. It cannot close the program around
  it, but where you put it, it runs as part of that program: it can read and
  assign the program's variables, `return`, `break` out of your loop, `goto`
  your labels and read `...`, inside `do ... end` or not. Sandbox the state, and
  where the program's own variables matter, evaluate the text on its own.

  ## Options

    * `:as` - `:expression` to take nothing but one expression, such as a
      formula a user typed into a field. Without it, `price = 0` is a statement
      and is accepted
    * `:file` - a name for the text, used in errors and `Lua.Program.origin/2`
    * `:line` - the line of `:file` the text starts on. Defaults to 1
    * `:max_nesting_depth` - how deeply the text may nest, or `:infinity`.
      Defaults to 200, as in `Lua.new/1`

      iex> {:ok, fragment} = Lua.Fragment.parse("price * 1.2")
      iex> fragment.kind
      :expr
      iex> {:error, error} = Lua.Fragment.parse("price = 0", as: :expression, file: "rule big")
      iex> {error.file, error.line, error.column}
      {"rule big", 1, 7}
      iex> error.errors
      ["rule big:1:7: expected one expression, got an assignment"]
  """
  @spec parse(String.t(), keyword()) :: {:ok, t()} | {:error, Lua.CompilerException.t()}
  def parse(source, opts \\ []) when is_binary(source) do
    opts = Keyword.validate!(opts, as: nil, file: nil, line: 1, max_nesting_depth: 200)

    if opts[:as] not in [nil, :expression] do
      raise ArgumentError, "the :as option takes :expression, got: #{inspect(opts[:as])}"
    end

    depth = opts[:max_nesting_depth]

    case {parse_text(source, depth), opts[:as]} do
      {{:ok, :expr, ast}, _} -> {:ok, fragment(:expr, ast, opts)}
      {{:ok, kind, ast}, nil} -> {:ok, fragment(kind, ast, opts)}
      # A call standing alone is read as a statement, and is an expression too.
      {{:ok, :block, %Block{stmts: [%Statement.CallStmt{call: call}]}}, :expression} -> {:ok, fragment(:expr, call, opts)}
      {{:ok, _, block}, :expression} -> {:error, parse_error(not_expression(source, depth, block), source, opts)}
      {{:error, error}, nil} -> {:error, parse_error(error, source, opts)}
      {{:error, error}, :expression} -> {:error, parse_error(expression_error(source, depth) || error, source, opts)}
    end
  end

  defp fragment(kind, ast, opts), do: %__MODULE__{kind: kind, ast: Template.locate(ast, opts[:file], opts[:line])}

  # What is wrong with the text read as an expression: the parser's own error
  # for `return <text>`, moved back to the text's columns.
  defp expression_error(source, depth) do
    prefix = "return "

    case Parser.parse_structured(prefix <> source, max_nesting_depth: depth, snippet: true) do
      {:error, [%{position: %{line: 1, column: column} = position} = error | _]} ->
        %{error | position: %{position | column: max(column - byte_size(prefix), 1)}}

      {:error, [error | _]} ->
        error

      {:ok, _} ->
        nil
    end
  rescue
    _ -> nil
  end

  defp not_expression(source, depth, %Block{stmts: stmts}) do
    got =
      case stmts do
        [] -> "nothing"
        [%Statement.Assign{} | _] -> "an assignment"
        [%Statement.Local{} | _] -> "a local declaration"
        _ -> "a statement"
      end

    # The parser takes some of these after `return`, so it has no error to give:
    # what is wrong then is the first statement after the first.
    position =
      case {expression_error(source, depth), stmts} do
        {%{position: position}, _} -> position
        {nil, [_, %{meta: %{start: start}} | _]} -> start
        {nil, [%{meta: %{start: start}} | _]} -> start
        {nil, _} -> nil
      end

    Parser.Error.new(:unexpected_token, "expected one expression, got #{got}", position)
  end

  defp parse_error(diagnostic, source, opts) do
    {line, column} =
      case diagnostic.position do
        %{line: line, column: column} -> {line + opts[:line] - 1, column}
        _ -> {nil, nil}
      end

    where = [opts[:file], line, column] |> Enum.reject(&is_nil/1) |> Enum.join(":")
    message = if where == "", do: diagnostic.message, else: "#{where}: #{diagnostic.message}"

    %Lua.CompilerException{
      errors: [message],
      diagnostics: [diagnostic],
      source: source,
      file: opts[:file],
      line: line,
      column: column
    }
  end

  # The text is data, so nothing in it may raise: the parser has inputs, such as a
  # comment inside some statements, on which it does.
  defp parse_text(source, depth) do
    result =
      case Lexer.tokenize_snippet(source) do
        {:ok, tokens} -> Parser.parse_template(tokens, depth)
        {:error, _} -> nil
      end

    case result do
      {:ok, _, _} ->
        result

      _ ->
        # A block's error says more than the one for "not an expression either".
        case Parser.parse_structured(source, max_nesting_depth: depth, snippet: true) do
          {:error, [error | _]} -> {:error, error}
          {:ok, _} -> result || unparsed()
        end
    end
  rescue
    _ -> unparsed()
  end

  defp unparsed, do: {:error, Parser.Error.new(:unexpected_token, "The text could not be parsed")}

  @doc "Like `parse/2`, raising `Lua.CompilerException` for text that is not Lua."
  @spec parse!(String.t(), keyword()) :: t()
  def parse!(source, opts \\ []) do
    case parse(source, opts) do
      {:ok, fragment} -> fragment
      {:error, error} -> raise error
    end
  end

  @doc """
  The variable called `name`. In a name position, such as `local \#{x} = 1`, it
  stands for the name itself.

  A list is a path, such as `http.get`. A part of it which is not a Lua name
  becomes an index, so a part chosen by a user is safe:

      iex> Lua.Fragment.to_source(Lua.Fragment.var([:http, :get]))
      "http.get"
      iex> Lua.Fragment.to_source(Lua.Fragment.var(["row", "unit price"]))
      "row[\\"unit price\\"]"

      iex> import Lua
      iex> x = Lua.Fragment.var("width")
      iex> {[area], _} = Lua.eval!(~LUA[local \#{x} = 3; return \#{x} * \#{x}])
      iex> area
      9
  """
  @spec var(String.t() | atom() | [String.t() | atom() | integer(), ...]) :: t()
  def var([root | keys]),
    do: %__MODULE__{kind: :expr, ast: Enum.reduce(keys, %Expr.Var{name: name!(root)}, &member(&2, &1))}

  def var(name) when is_binary(name) do
    path = String.split(name, ".")

    if match?([_, _ | _], path) and Enum.all?(path, &Lexer.name?/1) do
      raise ArgumentError, "#{inspect(name)} is not a Lua name. For a path, pass a list: #{inspect(path)}"
    end

    %__MODULE__{kind: :expr, ast: %Expr.Var{name: name!(name)}}
  end

  def var(name), do: %__MODULE__{kind: :expr, ast: %Expr.Var{name: name!(name)}}

  # A part of a path which is not a name is an index, so that any string is safe.
  defp member(table, key) when is_integer(key), do: %Expr.Index{table: table, key: %Expr.Number{value: key}}

  defp member(table, key) when is_binary(key) or (is_atom(key) and key not in [nil, true, false]) do
    key = to_string(key)

    if Lexer.name?(key),
      do: %Expr.Property{table: table, field: key},
      else: %Expr.Index{table: table, key: %Expr.String{value: key}}
  end

  defp member(_table, key), do: raise(ArgumentError, "a path takes names, strings and integers, got: #{inspect(key)}")

  @doc """
  A variable whose name nothing else in the program uses. The name is chosen
  when the program is assembled, the same way every time.

      iex> import Lua
      iex> item = Lua.Fragment.fresh("item")
      iex> loop = ~LUA[for _, \#{item} in ipairs(xs) do print(\#{item}) end]
      iex> Lua.Fragment.to_source(loop)
      "for _, item_1 in ipairs(xs) do\\n  print(item_1)\\nend\\n"
  """
  @spec fresh(String.t() | atom()) :: t()
  def fresh(base), do: %__MODULE__{kind: :expr, ast: %Expr.Var{name: {:fresh, make_ref(), name!(base)}}}

  @doc """
  Several arguments, table fields, returned values or parameter names in one
  hole. An empty one leaves no comma behind.

  A list gives values in order; a keyword list or map gives named table fields.

      iex> import Lua
      iex> more = Lua.Fragment.splice([2, 3])
      iex> {[sum], _} = Lua.eval!(~LUA[return math.max(1, \#{more})])
      iex> sum
      3
  """
  @spec splice(list() | map()) :: t()
  def splice(items) when is_list(items) or is_map(items), do: %__MODULE__{kind: :splice, ast: items}

  @doc """
  A table of options that disappears, comma and all, when nothing is in it.

  Fields whose value is in `:absent` (`[nil]` by default) are left out. A form
  that sends empty strings for blank inputs passes `absent: [nil, ""]`.

      iex> import Lua
      iex> options = Lua.Fragment.options([model: nil, region: ""], absent: [nil, ""])
      iex> Lua.Fragment.to_source(~LUA[ask("why?", \#{options})])
      "ask(\\"why?\\")\\n"
  """
  @spec options(Enumerable.t(), keyword()) :: t()
  def options(fields, opts \\ []) do
    absent = Keyword.get(Keyword.validate!(opts, absent: [nil]), :absent)

    case for({key, value} <- fields, value not in absent, do: {key, value}) do
      [] -> splice([])
      # A keyword list stays one, so that the table has its order.
      kept -> splice([if(Keyword.keyword?(kept), do: kept, else: Map.new(kept))])
    end
  end

  @doc """
  Names a piece, such as after the workflow step it came from. A runtime error
  raised by the piece reports the name, as `Lua.Program.origin/2` does. The
  innermost name wins.
  """
  @spec label(piece(), term()) :: t()
  def label(piece, label) do
    fragment = fragment!(piece)

    # Labelling copies the tree, which holds a piece used many times over only
    # once. So it is counted first.
    with {:error, {:limit, reason}} <- measure(fragment.ast, :infinity), do: raise(%Error{reason: reason})

    put = fn
      %{meta: %Meta{start: start} = meta} = node when is_map(start) ->
        %{node | meta: %{meta | start: Map.put_new(start, :label, label)}}

      node ->
        node
    end

    prepared =
      with {prepared, values, measure} <- fragment.prepared do
        {Prepared.label(prepared, label), values, measure}
      end

    %{fragment | ast: Fill.deep(fragment.ast, put), prepared: prepared}
  end

  @doc """
  Whether the piece is prepared: compiled with the module its template is in, so
  that running it only writes its values in, without compiling.

  A chunk, such as a template with no hole which runs by itself, is compiled
  already, so it is prepared. A fragment with no hole, such as an expression, is
  not: it is compiled as part of the program it is put in.

  A template with holes is prepared when it is statements which run by themselves, every
  hole is where a value goes, and every value is `nil`, a boolean, a number, a
  string, an atom, or a list, map or struct of these. The `p` modifier of `~LUA`
  fails the build for a template whose shape rules that out. `inspect/1` shows
  `compiled` for a prepared piece.

  A state with a `:max_source_bytes` or `:max_nesting_depth` which the program
  comes near compiles it all the same, to hold it to the limit.

      iex> Lua.Fragment.prepared?(~LUA"return \#{1} + 1")
      true

      iex> Lua.Fragment.prepared?(~LUA"return player.\#{"name"}")
      false
  """
  @spec prepared?(piece()) :: boolean()
  def prepared?(%Lua.Chunk{}), do: true
  def prepared?(%__MODULE__{prepared: prepared}), do: prepared != nil
  def prepared?(piece), do: match?(%__MODULE__{prepared: {_, _, _}}, fragment!(piece))

  @doc """
  The Lua text of a fragment.

  The text is for showing or storing. Blank lines and layout are not those of
  the templates.
  """
  @spec to_source(piece()) :: String.t()
  def to_source(piece) do
    fragment = fragment!(piece)
    with {:error, {:limit, reason}} <- measure(fragment.ast, :infinity), do: raise(%Error{reason: reason})

    case fragment do
      %{kind: :expr, ast: ast} -> [ast] |> wrap_expr() |> resolve() |> print_expr()
      %{kind: :block, ast: block} -> print(resolve(block))
      %{kind: :splice} -> raise ArgumentError, "a splice has no text of its own"
    end
  end

  @doc """
  Assembles a fragment into a `Lua.Program`: source text, the compiled chunk of
  that text, and where each line came from.

  `Lua.eval!/2` takes a fragment directly and is cheaper when the text is not
  needed.

  ## Options

    * `:source` - the chunk's name in runtime errors. Defaults to `"program-"` and
      eight characters from where its lines were written, so that programs from
      different places do not share a name

      iex> {:error, error} = Lua.Fragment.compile(Lua.Fragment.parse!("break"))
      iex> error.reason
      "'break' is outside a loop"
  """
  @spec compile(piece(), keyword()) :: {:ok, Program.t()} | {:error, Error.t()}
  def compile(piece, opts \\ []) do
    opts = Keyword.validate!(opts, [:source])

    with {:ok, fragment} <- gather(piece),
         {:ok, block, _size} <- unlimited(assemble(fragment)),
         source = print(block),
         {:ok, printed} <- reparse(source),
         origins = origins(block, printed),
         name = opts[:source] || chunk_name("program", origins),
         {:ok, proto} <- compile_block(printed, block, name),
         {:ok, %{depth: depth}} <- measure(printed, :infinity) do
      chunk = %Lua.Chunk{prototype: with_origins(proto, origins)}
      {:ok, %Program{source: source, chunk: chunk, origins: origins, depth: depth}}
    end
  end

  @doc "Like `compile/2`, raising `Lua.Fragment.Error`."
  @spec compile!(piece(), keyword()) :: Program.t()
  def compile!(piece, opts \\ []) do
    case compile(piece, opts) do
      {:ok, program} -> program
      {:error, error} -> raise error
    end
  end

  # For `eval!`. A program from one template is compiled straight from its tree,
  # so that an error's line is that template's own. When a line number could mean
  # two places, or the caller names the text, the printed program is compiled
  # instead, and an error names a line of that text. Either way the chunk keeps
  # where each line came from. A script sees the chunk's name, which is never a
  # path of the host.
  #
  # `limits` are the state's: the program meets the ones its text would, and the
  # text is only printed when that takes it, or when it is compiled.
  @doc false
  def to_chunk(piece, source, limits)

  # A template compiled with its module, when the state's limits allow what it
  # allows: its values are written over the constants that stood for them.
  def to_chunk(%__MODULE__{prepared: {%{size: size} = prepared, values, {extra_depth, extra_parts}}} = fragment, nil, %{
        max_source_bytes: max_bytes,
        max_nesting_depth: max_depth
      }) do
    depth = size.depth + extra_depth

    if (max_bytes == :infinity or text_bound(prepared, values, extra_depth, extra_parts) <= max_bytes) and
         fits_memory?(size.nodes + extra_parts, size.bytes + string_bytes(Tuple.to_list(values))) and
         (max_depth == :infinity or (depth * 2 <= max_depth and size.blocks <= max_depth)) do
      %Lua.Chunk{prototype: Prepared.prototype(prepared, values), format: Prepared.format(values)}
    else
      to_chunk(%{fragment | prepared: nil}, nil, %{max_source_bytes: max_bytes, max_nesting_depth: max_depth})
    end
  end

  def to_chunk(piece, source, limits) do
    %{max_source_bytes: max_bytes, max_nesting_depth: max_depth} = limits

    with {:ok, block, size} <- assemble(piece, max_bytes),
         :ok <- check_levels(size, max_depth),
         {base, lines} = own_lines(block, source),
         near_limit? = max_depth != :infinity and size.depth * 2 > max_depth,
         {:ok, text, tree} <- tree_to_compile(block, lines, near_limit? or max_bytes != :infinity),
         _ = text && check_text!(text, size.depth, limits),
         origins = origins(block, tree),
         name = source || chunk_name(base, origins),
         {:ok, proto} <- compile_block(tree, block, name) do
      %Lua.Chunk{prototype: with_origins(proto, origins)}
    else
      {:error, {:limit, reason}} -> raise Lua.CompilerException, reason
      {:error, error} -> raise error
    end
  end

  # No prepared program's text is longer than this: its template's, then each
  # string at its most escaped, then for each part a line indented as deep as the
  # program goes, with room for a number.
  defp text_bound(%{size: size, text_bytes: text_bytes}, values, extra_depth, extra_parts) do
    depth = size.depth + extra_depth
    text_bytes + 6 * string_bytes(Tuple.to_list(values)) + (size.nodes + extra_parts) * (2 * depth + 40)
  end

  defp string_bytes(text) when is_binary(text), do: byte_size(text)
  defp string_bytes([head | tail]), do: string_bytes(head) + string_bytes(tail)
  defp string_bytes(tuple) when is_tuple(tuple), do: string_bytes(Tuple.to_list(tuple))
  defp string_bytes(_other), do: 0

  # How large a program the tree of a fragment is.
  @doc false
  def size(%__MODULE__{ast: ast}) do
    {:ok, size} = measure(ast, :infinity)
    size
  end

  # `fragment!/1`, giving the error of a list that stands for too much.
  defp gather(piece) do
    {:ok, fragment!(piece)}
  rescue
    error in Error -> {:error, error}
  end

  defp unlimited({:error, {:limit, reason}}), do: {:error, %Error{reason: reason}}
  defp unlimited(result), do: result

  # `{source name, :templates | :printed}`: whose line numbers an error can use.
  defp own_lines(_block, source) when is_binary(source), do: {source, :printed}

  defp own_lines(block, nil) do
    starts =
      for %{meta: %Meta{start: %{line: line} = start}} <- all_statements(block),
          do: {start[:file], (start[:file_line] || line) - line, line, start[:label]}

    lines = Enum.map(starts, &elem(&1, 2))
    templates = Enum.uniq_by(starts, fn {file, offset, _, _} -> {file, offset} end)

    one_step_a_line? =
      starts |> Enum.uniq_by(fn {_, _, line, label} -> {line, label} end) |> length() == lines |> Enum.uniq() |> length()

    case templates do
      [] ->
        {"template", :templates}

      # Without a file, pieces parsed apart all start at line 1.
      [{file, _, _, _}] ->
        if one_step_a_line? and (file != nil or lines == Enum.sort(lines)),
          do: {"template", :templates},
          else: {"program", :printed}

      _ ->
        {"program", :printed}
    end
  end

  defp tree_to_compile(block, :templates, false), do: {:ok, nil, block}
  defp tree_to_compile(block, :templates, true), do: {:ok, print(block), block}

  defp tree_to_compile(block, :printed, _limited?) do
    text = print(block)
    with {:ok, printed} <- reparse(text), do: {:ok, text, printed}
  end

  defp check_text!(text, depth, limits) do
    with {:error, message} <- Limits.check_source_size(byte_size(text), limits.max_source_bytes) do
      raise Lua.CompilerException, message
    end

    check_nesting!(text, depth, limits.max_nesting_depth)
  end

  # Holds a program's text to a state's `:max_nesting_depth`, by parsing it where
  # its tree is deep enough for that to be in question.
  @doc false
  def check_nesting!(_text, _depth, :infinity), do: :ok
  def check_nesting!(_text, depth, limit) when is_integer(depth) and depth * 2 <= limit, do: :ok

  def check_nesting!(text, _depth, limit) do
    case Parser.parse_structured(text, max_nesting_depth: limit) do
      {:ok, _} -> :ok
      {:error, errors} -> raise Lua.CompilerException, {:parse_errors, errors, text}
    end
  end

  # Each block inside another takes a level at least, and so does each table,
  # argument list and unary operator inside another. So a tree that is certainly
  # too deep for the parser is refused before any text of it is written.
  defp check_levels(_size, :infinity), do: :ok
  defp check_levels(%{blocks: blocks, nest: nest}, limit) when blocks <= limit and nest <= limit, do: :ok

  defp check_levels(%{blocks: blocks, nest: nest}, limit) do
    what = if blocks > limit, do: "blocks nest #{blocks} deep", else: "expressions nest #{nest} deep"
    raise Lua.CompilerException, "chunk has too many syntax levels (limit is #{limit}, #{what})"
  end

  defp fits_memory?(parts, bytes), do: parts * @part_bytes + bytes <= Limits.max_string_bytes()

  defp too_large do
    "the program is too large: it may take #{Limits.max_string_bytes()} bytes, counting #{@part_bytes} for each " <>
      "part of its syntax tree"
  end

  # A fragment can hold one piece many times over, and so stand for far more than
  # the memory it takes. Counts it, and stops where it is past what a program may
  # be, so that nothing after walks it without end.
  defp measure(ast, max_bytes) do
    {:ok, measure(ast, {0, 0, 0}, %{nodes: 0, bytes: 0, depth: 0, blocks: 0, nest: 0}, max_bytes)}
  catch
    {:too_big, reason} -> {:error, {:limit, reason}}
  end

  defp measure(%kind{} = node, {depth, blocks, nest}, size, max) do
    {depth, blocks} = {depth + levels(node), if(kind == Block, do: blocks + 1, else: blocks)}

    size = %{
      size
      | nodes: size.nodes + 1,
        depth: max(size.depth, depth),
        blocks: max(size.blocks, blocks),
        nest: max(size.nest, nest)
    }

    cond do
      not fits_memory?(size.nodes, size.bytes) ->
        throw({:too_big, too_large()})

      # No text is shorter than a quarter of its parts.
      max != :infinity and size.nodes > 4 * max + 16 ->
        throw({:too_big, "source exceeds max_source_bytes (#{max} bytes)"})

      true ->
        measure_children(node, {depth, blocks, nest}, size, max)
    end
  end

  defp measure([head | tail], at, size, max), do: measure(tail, at, measure(head, at, size, max), max)
  defp measure(tuple, at, size, max) when is_tuple(tuple), do: measure(Tuple.to_list(tuple), at, size, max)

  defp measure(text, _at, size, max) when is_binary(text) do
    size = %{size | bytes: size.bytes + byte_size(text)}

    cond do
      max != :infinity and size.bytes > max -> throw({:too_big, "source exceeds max_source_bytes (#{max} bytes)"})
      not fits_memory?(size.nodes, size.bytes) -> throw({:too_big, too_large()})
      true -> size
    end
  end

  defp measure(_other, _at, size, _max), do: size

  # What the parser reads with a level more than what holds it. A function called
  # and an object indexed take none.
  defp measure_children(%Expr.Table{fields: fields}, at, size, max), do: measure(fields, deeper(at), size, max)

  defp measure_children(%Expr.UnOp{operand: operand}, at, size, max), do: measure(operand, deeper(at), size, max)

  defp measure_children(%Expr.Call{func: func, args: args}, at, size, max),
    do: measure(args, deeper(at), measure(func, at, size, max), max)

  defp measure_children(%Expr.MethodCall{object: object, method: method, args: args}, at, size, max),
    do: measure(args, deeper(at), measure([object, method], at, size, max), max)

  defp measure_children(node, at, size, max),
    do: node |> Map.from_struct() |> Map.delete(:meta) |> Map.values() |> measure(at, size, max)

  defp deeper({depth, blocks, nest}), do: {depth, blocks, nest + 1}

  # The parser holds a level for every assignment target after the first while it
  # reads what follows, and a splice can put any number of them there.
  defp levels(%Statement.Assign{targets: targets}), do: length(targets)
  defp levels(_node), do: 1

  # Errors

  # Adds where the failing line was written to a runtime error of a program.
  @doc false
  def locate_error(%Lua.RuntimeException{origin: nil} = error, %Lua.Chunk{prototype: proto}) do
    case origin_at(proto, error) do
      nil -> error
      origin -> %{error | origin: origin}
    end
  end

  def locate_error(error, _chunk), do: error

  # Where the line an error names was written, when the error is from `proto`'s
  # text. A prototype compiled by an earlier release has no `:origins` key.
  @doc false
  def origin_at(%{source: source} = proto, %{source: source, line: line}) when is_integer(line) do
    case Map.get(proto, :origins) do
      [_ | _] = origins -> Program.find_origin(origins, line)
      _ -> nil
    end
  end

  def origin_at(_proto, _error), do: nil

  # An error names its line and the source name, not the function that failed. So
  # that the two find the right place, a name that was not given ends in a hash of
  # where the program's lines were written: programs that differ in that do not
  # share a name. The line is part of it, since two templates of one file differ
  # in nothing else. A path outside the project counts by its folder and file
  # alone, so that the name does not change with where the project is built.
  defp chunk_name(base, []), do: base

  defp chunk_name(base, origins) do
    places = Enum.map(origins, fn {line, origin} -> {line, %{origin | file: portable(origin.file)}} end)
    hash = places |> :erlang.phash2(4_294_967_296) |> Integer.to_string(16) |> String.downcase()
    base <> "-" <> String.pad_leading(hash, 8, "0")
  end

  defp portable(file) when is_binary(file) do
    if Path.type(file) == :absolute, do: file |> Path.split() |> Enum.take(-2) |> Path.join(), else: file
  end

  defp portable(file), do: file

  # A prepared template's prototype after its origins changed. The name is where
  # the compiler wrote it, in the line instructions and the calls, and a string
  # of the script which happens to equal it stays.
  @doc false
  def renamed(%{source: old, origins: origins} = proto), do: rename_source(proto, old, chunk_name("template", origins))

  defp rename_source(%Lua.Compiler.Prototype{source: old} = proto, old, new) do
    %{
      proto
      | source: new,
        instructions: rename_source(proto.instructions, old, new),
        bytecode: rename_source(proto.bytecode, old, new),
        goto_targets: Map.new(proto.goto_targets, fn {label, target} -> {label, rename_source(target, old, new)} end),
        prototypes: rename_source(proto.prototypes, old, new)
    }
  end

  defp rename_source({:source_line, line, old}, old, new), do: {:source_line, line, new}
  defp rename_source({old, 0, hint}, old, new), do: {new, 0, hint}
  defp rename_source([head | tail], old, new), do: [rename_source(head, old, new) | rename_source(tail, old, new)]

  defp rename_source(tuple, old, new) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> rename_source(old, new) |> List.to_tuple()

  defp rename_source(map, old, new) when is_map(map),
    do: :maps.map(fn _key, value -> rename_source(value, old, new) end, map)

  defp rename_source(other, _old, _new), do: other

  # Every function of the program keeps the part of the table that covers its
  # own lines, so that one the host calls later can still say where it failed.
  # The whole table in each would be copied once per function whenever the state
  # goes to another process.
  defp with_origins(proto, origins) do
    %{proto | origins: origins, prototypes: Enum.map(proto.prototypes, &with_origins(&1, covering(origins, &1)))}
  end

  defp covering(origins, %{lines: {first, last}} = proto) do
    last = last_line(proto, last)
    {before, rest} = Enum.split_while(origins, fn {line, _} -> line < first end)
    Enum.take(before, -1) ++ Enum.take_while(rest, fn {line, _} -> line <= last end)
  end

  # `:lines` only counts a body's own statements, not those of the blocks and
  # functions inside them.
  defp last_line(%{instructions: instructions, prototypes: prototypes}, last) do
    Enum.reduce(prototypes, last_instruction_line(instructions, last), &last_line/2)
  end

  defp last_instruction_line({:source_line, line, _file}, last), do: max(line, last)
  defp last_instruction_line(list, last) when is_list(list), do: Enum.reduce(list, last, &last_instruction_line/2)

  defp last_instruction_line(tuple, last) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> last_instruction_line(last)

  defp last_instruction_line(_other, last), do: last

  # Assembly

  defp assemble(piece, max_bytes \\ :infinity) do
    case fragment!(piece) do
      %{kind: :block, ast: block} ->
        with {:ok, size} <- measure(block, max_bytes),
             block = resolve(block),
             :ok <- check_tree(block),
             :ok <- check_context(block) do
          {:ok, block, size}
        end

      %{kind: kind} = fragment ->
        case Fill.statements(fragment) do
          {:ok, stmts} -> assemble(block(stmts), max_bytes)
          :error -> {:error, %Error{reason: "a program is made of statements, and this fragment is #{article(kind)}"}}
        end
    end
  end

  defp article(:expr), do: "an expression; start it with return"
  defp article(:splice), do: "a splice"

  # A tree built by hand can hold anything where a name goes, and names are
  # printed as they are.
  defp check_tree(block) do
    Fill.each(block, fn node ->
      Enum.each(names(node), fn name ->
        if !(name == :vararg or (is_binary(name) and Lexer.name?(name))) do
          throw({:invalid, %{at(node) | reason: "#{inspect(name)} is not a Lua name"}})
        end
      end)

      with %Block{stmts: stmts} <- node,
           [_ | _] = early <- Enum.drop(stmts, -1),
           %Statement.Return{} = return <- Enum.find(early, &match?(%Statement.Return{}, &1)) do
        throw({:invalid, %{at(return) | reason: "'return' must be the last statement of its block"}})
      end
    end)

    :ok
  catch
    {:invalid, error} -> {:error, error}
  end

  defp names(%Expr.Var{name: name}), do: [name]
  defp names(%Expr.Property{field: field}), do: [field]
  defp names(%Expr.MethodCall{method: method}), do: [method]
  defp names(%Expr.Function{params: params}), do: params
  defp names(%Statement.Local{names: names}), do: names
  defp names(%Statement.LocalFunc{name: name, params: params}), do: [name | params]
  defp names(%Statement.FuncDecl{name: name, params: params}), do: name ++ params
  defp names(%Statement.ForNum{var: var}), do: [var]
  defp names(%Statement.ForIn{vars: vars}), do: vars
  defp names(%Statement.Goto{label: label}), do: [label]
  defp names(%Statement.Label{name: name}), do: [name]
  defp names(_), do: []

  defp check_context(block) do
    case Parser.ContextCheck.check(Chunk.new(block)) do
      :ok ->
        :ok

      {:error, reason, pos} ->
        reason =
          case reason do
            :break_outside_loop -> "'break' is outside a loop"
            :vararg_outside_vararg_function -> "'...' is outside a vararg function"
          end

        {:error, %{at_position(pos) | reason: reason}}
    end
  end

  # Gives each `fresh/1` variable a name, in order of first appearance.
  # Most pieces have no fresh name, and finding that out is much cheaper than
  # collecting every name.
  defp resolve(ast), do: if(fresh?(ast), do: resolve_fresh(ast), else: ast)

  defp fresh?({:fresh, _, _}), do: true
  defp fresh?(%Meta{}), do: false
  defp fresh?(%_{} = node), do: fresh?(Map.values(Map.from_struct(node)))
  defp fresh?([head | tail]), do: fresh?(head) or fresh?(tail)
  defp fresh?(tuple) when is_tuple(tuple), do: fresh?(Tuple.to_list(tuple))
  defp fresh?(_), do: false

  defp resolve_fresh(ast) do
    {used, fresh} = collect_names(ast)

    {chosen, _, _} =
      Enum.reduce(fresh, {%{}, used, %{}}, fn {ref, base}, {chosen, used, counts} ->
        n = Enum.find(Stream.iterate(Map.get(counts, base, 0) + 1, &(&1 + 1)), &("#{base}_#{&1}" not in used))
        name = "#{base}_#{n}"
        {Map.put(chosen, ref, name), MapSet.put(used, name), Map.put(counts, base, n)}
      end)

    if chosen == %{}, do: ast, else: rename(ast, chosen)
  end

  defp collect_names(ast) do
    {used, fresh} =
      reduce_terms(ast, {MapSet.new(), []}, fn
        {:fresh, ref, base}, {used, fresh} -> {used, [{ref, base} | fresh]}
        name, {used, fresh} when is_binary(name) -> {MapSet.put(used, name), fresh}
        _, acc -> acc
      end)

    {used, fresh |> Enum.reverse() |> Enum.uniq_by(&elem(&1, 0))}
  end

  # Visits names and strings, in the order a reader meets them.
  defp reduce_terms({:fresh, _, _} = fresh, acc, fun), do: fun.(fresh, acc)
  defp reduce_terms(%Meta{}, acc, _fun), do: acc

  defp reduce_terms(%_{} = node, acc, fun) do
    node
    |> Map.from_struct()
    |> Enum.sort_by(fn {key, _} -> order(key) end)
    |> Enum.reduce(acc, fn {_, value}, acc -> reduce_terms(value, acc, fun) end)
  end

  defp reduce_terms(list, acc, fun) when is_list(list), do: Enum.reduce(list, acc, &reduce_terms(&1, &2, fun))
  defp reduce_terms(tuple, acc, fun) when is_tuple(tuple), do: reduce_terms(Tuple.to_list(tuple), acc, fun)
  defp reduce_terms(other, acc, fun), do: fun.(other, acc)

  # Source order of the fields of a node that has more than one.
  defp order(key) when key in [:targets, :names, :name, :var, :vars, :func, :object, :table, :left], do: 0
  defp order(key) when key in [:params, :start, :condition, :iterators, :method, :field], do: 1
  defp order(key) when key in [:body], do: 4
  defp order(key) when key in [:elseifs, :step], do: 3
  defp order(key) when key in [:else_block], do: 5
  defp order(_), do: 2

  defp rename({:fresh, ref, _}, chosen), do: Map.fetch!(chosen, ref)
  defp rename(%Meta{} = meta, _), do: meta

  defp rename(%struct{} = node, chosen),
    do: struct(struct, Map.new(Map.from_struct(node), fn {k, v} -> {k, rename(v, chosen)} end))

  defp rename(list, chosen) when is_list(list), do: Enum.map(list, &rename(&1, chosen))
  defp rename(tuple, chosen) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> rename(chosen) |> List.to_tuple()
  defp rename(other, _), do: other

  # Text and compilation

  defp print(%Block{} = block), do: PrettyPrinter.print(Chunk.new(block))

  defp wrap_expr([expr]), do: %Block{stmts: [%Statement.Return{values: [expr], meta: %Meta{}}]}
  defp print_expr(block), do: block |> print() |> String.replace_prefix("return ", "") |> String.trim_trailing("\n")

  defp reparse(source) do
    case Parser.parse(source) do
      {:ok, %Chunk{block: block}} -> {:ok, block}
      {:error, message} -> {:error, %Error{reason: "the printed program does not parse:\n#{message}"}}
    end
  end

  defp compile_block(block, original, source) do
    case Lua.Compiler.compile(Chunk.new(block), source: source) do
      {:ok, proto} -> {:ok, proto}
      {:error, message} -> {:error, %{locate_goto(original, message) | reason: to_string(message)}}
    end
  end

  # A label error names the label: report the second definition of one defined
  # twice, or the first `goto` to one that cannot be reached.
  defp locate_goto(block, message) do
    message = to_string(message)

    with [_, name] <- Regex.run(~r/'([^']+)'/, message),
         statement when statement != nil <- failing_statement(block, message, name) do
      at(statement)
    else
      _ -> %Error{}
    end
  end

  # The message names a label, or for a jump into a scope the local crossed.
  defp failing_statement(block, message, name) do
    cond do
      message =~ "into the scope" -> goto_past(block, name)
      message =~ "already defined" -> named(all_statements(block), name, true)
      true -> named(all_statements(block), name, false)
    end
  end

  # The first `goto` to a label further on in an enclosing block, with `local`
  # declared between the two and something left for it to be in scope for.
  defp goto_past(%Block{stmts: stmts} = block, local) do
    indexed = Enum.with_index(stmts)

    Enum.find_value(indexed, fn
      {%Statement.Label{name: label}, j} ->
        if Enum.any?(Enum.drop(stmts, j + 1), &(not match?(%Statement.Label{}, &1))),
          do: goto_before(Enum.take(stmts, j), label, local)

      _ ->
        nil
    end) || goto_in_blocks(Map.from_struct(block).stmts, local)
  end

  defp goto_before(stmts, label, local) do
    stmts
    |> Enum.reverse()
    |> Enum.drop_while(&(not declares?(&1, local)))
    |> Enum.drop(1)
    |> Enum.reverse()
    |> then(&all_statements(%Block{stmts: &1}))
    |> named(label, false)
  end

  defp goto_in_blocks(%Block{} = block, local), do: goto_past(block, local)
  defp goto_in_blocks(%Meta{}, _local), do: nil
  defp goto_in_blocks(%_{} = node, local), do: node |> Map.from_struct() |> Map.values() |> goto_in_blocks(local)
  defp goto_in_blocks(list, local) when is_list(list), do: Enum.find_value(list, &goto_in_blocks(&1, local))
  defp goto_in_blocks(tuple, local) when is_tuple(tuple), do: goto_in_blocks(Tuple.to_list(tuple), local)
  defp goto_in_blocks(_, _), do: nil

  defp declares?(%Statement.Local{names: names}, local), do: local in names
  defp declares?(%Statement.LocalFunc{name: name}, local), do: name == local
  defp declares?(_statement, _local), do: false

  defp named(statements, label, true) do
    statements |> Enum.filter(&match?(%Statement.Label{name: ^label}, &1)) |> Enum.at(1)
  end

  defp named(statements, label, false), do: Enum.find(statements, &match?(%Statement.Goto{label: ^label}, &1))

  defp at(%{meta: %Meta{start: start}}), do: at_position(start)
  defp at(_), do: %Error{}

  defp at_position(%{line: line} = pos), do: %Error{line: pos[:file_line] || line, file: pos[:file], label: pos[:label]}
  defp at_position(_), do: %Error{}

  # All statements, in the order they are written.
  defp all_statements(ast), do: ast |> statements_in([]) |> Enum.reverse()

  defp statements_in(%Block{stmts: stmts}, acc) do
    Enum.reduce(stmts, acc, fn stmt, acc -> stmts_in_fields(stmt, [stmt | acc]) end)
  end

  defp statements_in(%Meta{}, acc), do: acc
  defp statements_in(%_{} = node, acc), do: stmts_in_fields(node, acc)
  defp statements_in(list, acc) when is_list(list), do: Enum.reduce(list, acc, &statements_in/2)
  defp statements_in(tuple, acc) when is_tuple(tuple), do: statements_in(Tuple.to_list(tuple), acc)
  defp statements_in(_, acc), do: acc

  defp stmts_in_fields(node, acc) do
    node
    |> Map.from_struct()
    |> Enum.sort_by(fn {key, _} -> order(key) end)
    |> Enum.reduce(acc, fn {_, value}, acc -> statements_in(value, acc) end)
  end

  # Printing and parsing keep the statements, so the two lists pair up.
  # Sorted by line, because a `repeat` loop's condition is visited before its body.
  defp origins(original, printed) do
    origins =
      for {statement, %{meta: %Meta{start: %{line: at}}}} <-
            Enum.zip(all_statements(original), all_statements(printed)),
          origin = origin_of(statement) do
        {at, origin}
      end

    Enum.sort_by(origins, &elem(&1, 0))
  end

  defp origin_of(%{meta: %Meta{start: %{line: line} = from}}),
    do: %{label: from[:label], file: from[:file], line: from[:file_line] || line}

  defp origin_of(_statement), do: nil

  # Pieces

  defp block(stmts), do: %__MODULE__{kind: :block, ast: %Block{stmts: stmts}}

  # A list of pieces is the pieces in order, as one block.
  @doc false
  def fragment!(%__MODULE__{} = fragment), do: fragment
  # A list of one piece is that piece, so that it stays prepared.
  def fragment!([%__MODULE__{kind: :block} = fragment]), do: fragment
  def fragment!(%Lua.Chunk{} = chunk), do: block(statements!(chunk))
  def fragment!(pieces) when is_list(pieces), do: block(statements!(pieces))

  def fragment!(other) do
    raise ArgumentError,
          "expected a fragment, a chunk written with ~LUA, or a list of them, got: #{inspect(other, limit: 3)}"
  end

  # One list can hold another many times over, so every item looked at is
  # counted, and every statement it gives.
  defp statements!(piece), do: piece |> statements!([], {[], Limits.max_element_count()}) |> elem(0) |> Enum.reverse()

  defp statements!(_piece, _at, {_stmts, left}) when left < 0 do
    raise %Error{reason: "a list of pieces stands for more than #{Limits.max_element_count()} statements"}
  end

  defp statements!(piece, _at, {stmts, left}) when piece in [nil, false], do: {stmts, left - 1}

  defp statements!(pieces, at, {stmts, left}) when is_list(pieces) do
    pieces
    |> Enum.with_index(1)
    |> Enum.reduce({stmts, left - 1}, fn {piece, i}, acc -> statements!(piece, [i | at], acc) end)
  end

  defp statements!(piece, at, {stmts, left}) do
    case Fill.statements(piece) do
      {:ok, more} ->
        case left - length(more) do
          left when left >= 0 -> {Enum.reverse(more, stmts), left}
          left -> statements!(nil, at, {stmts, left})
        end

      :error ->
        item = if at == [], do: "", else: "item #{at |> Enum.reverse() |> Enum.join(".")} of the list: "

        raise ArgumentError,
              "#{item}expected a fragment made of statements, or a chunk written with ~LUA, " <>
                "got: #{inspect(piece, limit: 3)}#{not_a_piece(piece)}"
    end
  end

  defp not_a_piece(text) when is_binary(text), do: ". Text is not a piece until Lua.Fragment.parse!/2 has read it"

  defp not_a_piece(%Program{}), do: ". A compiled program cannot be a piece; use the fragment it was made from"

  defp not_a_piece(_), do: ""

  defp name!(name) when is_binary(name) or (is_atom(name) and name not in [nil, true, false]) do
    string = to_string(name)
    if Lexer.name?(string), do: string, else: raise(ArgumentError, "#{inspect(name)} is not a Lua name")
  end

  defp name!(name), do: raise(ArgumentError, "#{inspect(name)} is not a Lua name")
end

defimpl Inspect, for: Lua.Fragment do
  def inspect(%{kind: :splice, ast: items}, opts) do
    items = if is_list(items), do: Enum.take(items, 6), else: [items]

    shown =
      Enum.map_join(items, ", ", fn
        %Lua.Fragment{} -> "a fragment"
        item -> Kernel.inspect(item, limit: 5, printable_limit: 40, custom_options: opts.custom_options)
      end)

    "#Lua.Fragment<splice: #{shown}>"
  end

  def inspect(%{kind: kind} = fragment, _opts) do
    noun = if kind == :expr, do: "expression", else: "statements"

    compiled = if fragment.prepared, do: ", compiled", else: ""

    "#Lua.Fragment<#{Lua.Fragment.Preview.describe(fragment, noun)}#{compiled}>"
  end
end
