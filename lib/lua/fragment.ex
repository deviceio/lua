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
      iex> body = Lua.Fragment.join(Enum.map([1, 2, 3], step))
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
  alias Lua.Fragment.Template
  alias Lua.Lexer
  alias Lua.Parser
  alias Lua.Program
  alias Lua.VM.Limits

  @typedoc """
  A piece of a program. `:kind` says where it can go: `:expr` where a value
  goes, `:block` where statements go, `:splice` in a list.
  """
  @type t :: %__MODULE__{kind: :expr | :block | :splice, ast: term()}

  defstruct [:kind, :ast]

  @doc """
  Parses Lua text that is only known at runtime, on its own: it can be a block
  of statements or one expression, and it cannot close the program around it.

  Holes are not read: `\#{` in this text is plain Lua. That the text is Lua does
  not make it safe to run; run untrusted programs in a sandbox as before.

  ## Options

    * `:file` - a name for the text, used in errors and `Lua.Program.origin/2`
    * `:line` - the line of `:file` the text starts on. Defaults to 1
    * `:max_nesting_depth` - how deeply the text may nest, or `:infinity`.
      Defaults to 200, as in `Lua.new/1`

      iex> {:ok, fragment} = Lua.Fragment.parse("price * 1.2")
      iex> fragment.kind
      :expr
      iex> {:error, error} = Lua.Fragment.parse("end os.exit() do")
      iex> error.type
      :unexpected_token
  """
  @spec parse(String.t(), keyword()) :: {:ok, t()} | {:error, Parser.Error.t()}
  def parse(source, opts \\ []) when is_binary(source) do
    opts = Keyword.validate!(opts, file: nil, line: 1, max_nesting_depth: 200)
    depth = opts[:max_nesting_depth]

    result =
      case Lexer.tokenize(source) do
        {:ok, tokens} -> Parser.parse_template(tokens, depth)
        {:error, _} -> nil
      end

    case result do
      {:ok, kind, ast} ->
        {:ok, %__MODULE__{kind: kind, ast: Template.locate(ast, opts[:file], opts[:line])}}

      _ ->
        case Parser.parse_structured(source, max_nesting_depth: depth) do
          {:error, [error | _]} -> {:error, error}
          {:ok, _} -> result
        end
    end
  end

  @doc "Like `parse/2`, raising `Lua.CompilerException` for text that is not Lua."
  @spec parse!(String.t(), keyword()) :: t()
  def parse!(source, opts \\ []) do
    case parse(source, opts) do
      {:ok, fragment} -> fragment
      {:error, error} -> raise Lua.CompilerException, {:parse_errors, [error], source}
    end
  end

  @doc """
  The variable called `name`. In a name position, such as `local \#{x} = 1`, it
  stands for the name itself.

      iex> import Lua
      iex> x = Lua.Fragment.var("width")
      iex> {[area], _} = Lua.eval!(~LUA[local \#{x} = 3; return \#{x} * \#{x}])
      iex> area
      9
  """
  @spec var(String.t() | atom()) :: t()
  def var(name), do: %__MODULE__{kind: :expr, ast: %Expr.Var{name: name!(name)}}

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
      kept -> splice([Map.new(kept)])
    end
  end

  @doc """
  `value`, or `default` when `value` is in `:absent` (`[nil]` by default).

      iex> Lua.Fragment.coalesce("", "Summarize this.", absent: [nil, ""])
      "Summarize this."
      iex> Lua.Fragment.coalesce("", "Summarize this.")
      ""
  """
  @spec coalesce(term(), term(), keyword()) :: term()
  def coalesce(value, default, opts \\ []) do
    if value in Keyword.get(Keyword.validate!(opts, absent: [nil]), :absent), do: default, else: value
  end

  @doc """
  Pieces in order, as one block. `nil`s are skipped, and locals are shared; wrap
  a piece in `scope/1` to keep them to itself.
  """
  @spec join([t() | Lua.Chunk.t() | nil]) :: t()
  def join(pieces) when is_list(pieces), do: block(Enum.flat_map(pieces, &statements!/1))

  @doc "Wraps a piece in `do ... end`, so that its locals stay inside."
  @spec scope(t() | Lua.Chunk.t()) :: t()
  def scope(piece), do: block([%Statement.Do{body: %Block{stmts: statements!(piece)}, meta: %Meta{}}])

  @doc """
  Names a piece, such as after the workflow step it came from. A runtime error
  raised by the piece reports the name, as `Lua.Program.origin/2` does. The
  innermost name wins.
  """
  @spec label(t() | Lua.Chunk.t(), term()) :: t()
  def label(piece, label) do
    fragment = fragment!(piece)

    put = fn
      %{meta: %Meta{start: start} = meta} = node when is_map(start) ->
        %{node | meta: %{meta | start: Map.put_new(start, :label, label)}}

      node ->
        node
    end

    %{fragment | ast: Fill.deep(fragment.ast, put)}
  end

  @doc """
  The Lua text of a fragment.

  The text is for showing or storing. Blank lines and layout are not those of
  the templates.
  """
  @spec to_source(t() | Lua.Chunk.t()) :: String.t()
  def to_source(piece) do
    case fragment!(piece) do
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

    * `:source` - the chunk's name in runtime errors. Defaults to `"program"`

      iex> {:error, error} = Lua.Fragment.compile(Lua.Fragment.parse!("break"))
      iex> error.reason
      "'break' is outside a loop"
  """
  @spec compile(t() | Lua.Chunk.t(), keyword()) :: {:ok, Program.t()} | {:error, Error.t()}
  def compile(piece, opts \\ []) do
    opts = Keyword.validate!(opts, source: "program")

    with {:ok, block} <- assemble(piece),
         source = print(block),
         {:ok, printed} <- reparse(source),
         {:ok, proto} <- compile_block(printed, block, opts[:source]) do
      origins = origins(block, printed)
      {:ok, %Program{source: source, chunk: %Lua.Chunk{prototype: proto, origins: origins}, origins: origins}}
    end
  end

  @doc "Like `compile/2`, raising `Lua.Fragment.Error`."
  @spec compile!(t() | Lua.Chunk.t(), keyword()) :: Program.t()
  def compile!(piece, opts \\ []) do
    case compile(piece, opts) do
      {:ok, program} -> program
      {:error, error} -> raise error
    end
  end

  # For `eval!`. A program from one file is compiled straight from its tree, so
  # that an error's line is that file's own. When a line number could mean two
  # places, or the caller names the text, the printed program is compiled
  # instead, and an error names a line of that text. Either way the chunk keeps
  # where each line came from.
  #
  # A state's `:max_source_bytes` is measured on the program's text, which is
  # only printed when there is a limit or it is compiled.
  @doc false
  def to_chunk(piece, source \\ nil, max_source_bytes \\ :infinity) do
    with {:ok, block} <- assemble(piece),
         {name, lines} = own_lines(block, source),
         {:ok, text, tree} <- tree_to_compile(block, lines, max_source_bytes),
         {:ok, proto} <- compile_block(tree, block, name) do
      if text, do: check_size!(text, max_source_bytes)
      %Lua.Chunk{prototype: proto, origins: origins(block, tree)}
    else
      {:error, error} -> raise error
    end
  end

  # `{source name, :templates | :printed}`: whose line numbers an error can use.
  defp own_lines(_block, source) when is_binary(source), do: {source, :printed}

  defp own_lines(block, nil) do
    starts =
      for %{meta: %Meta{start: %{line: line} = start}} <- all_statements(block), do: {start[:file], line, start[:label]}

    case starts |> Enum.map(&elem(&1, 0)) |> Enum.uniq() do
      [file] ->
        lines = Enum.map(starts, &elem(&1, 1))

        one_step_a_line? =
          starts |> Enum.uniq_by(&{elem(&1, 1), elem(&1, 2)}) |> length() == lines |> Enum.uniq() |> length()

        # Without a file, pieces parsed apart all start at line 1.
        if one_step_a_line? and (file != nil or lines == Enum.sort(lines)),
          do: {if(file, do: Path.basename(file), else: "template"), :templates},
          else: {"program", :printed}

      [] ->
        {"template", :templates}

      _ ->
        {"program", :printed}
    end
  end

  defp tree_to_compile(block, :templates, :infinity), do: {:ok, nil, block}
  defp tree_to_compile(block, :templates, _max), do: {:ok, print(block), block}

  defp tree_to_compile(block, :printed, max) do
    text = print(block)
    check_size!(text, max)

    with {:ok, printed} <- reparse(text), do: {:ok, nil, printed}
  end

  defp check_size!(text, max) do
    with {:error, message} <- Limits.check_source_size(byte_size(text), max) do
      raise Lua.CompilerException, message
    end
  end

  # Errors

  # Adds where the failing line was written to a runtime error of a program.
  @doc false
  def locate_error(%Lua.RuntimeException{line: line, source: source, origin: nil} = error, %Lua.Chunk{} = chunk)
      when is_integer(line) do
    with [_ | _] = origins <- Map.get(chunk, :origins),
         ^source <- chunk.prototype.source,
         %{} = origin <- Program.origin(%Program{origins: origins}, line) do
      %{error | origin: origin}
    else
      _ -> error
    end
  end

  def locate_error(error, _chunk), do: error

  # Assembly

  defp assemble(piece) do
    case fragment!(piece) do
      %{kind: :block, ast: block} ->
        block = resolve(block)

        with :ok <- check_tree(block),
             :ok <- check_context(block) do
          {:ok, block}
        end

      %{kind: kind} = fragment ->
        case Fill.statements(fragment) do
          {:ok, stmts} -> assemble(block(stmts))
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

  # A goto error names a label; report the first goto to it.
  defp locate_goto(block, message) do
    with [_, label] <- Regex.run(~r/'([^']+)'/, to_string(message)),
         %Statement.Goto{} = goto <- Enum.find(all_statements(block), &match?(%Statement.Goto{label: ^label}, &1)) do
      at(goto)
    else
      _ -> %Error{}
    end
  end

  defp at(%{meta: %Meta{start: start}}), do: at_position(start)
  defp at(_), do: %Error{}

  defp at_position(%{line: line} = pos), do: %Error{line: line, file: pos[:file], label: pos[:label]}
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
      for {%{meta: %Meta{start: %{line: line} = from}}, %{meta: %Meta{start: %{line: at}}}} <-
            Enum.zip(all_statements(original), all_statements(printed)) do
        {at, %{label: from[:label], file: from[:file], line: line}}
      end

    Enum.sort_by(origins, &elem(&1, 0))
  end

  # Pieces

  defp block(stmts), do: %__MODULE__{kind: :block, ast: %Block{stmts: stmts}}

  defp fragment!(%__MODULE__{} = fragment), do: fragment
  defp fragment!(%Lua.Chunk{} = chunk), do: block(statements!(chunk))

  defp statements!(nil), do: []

  defp statements!(piece) do
    case Fill.statements(piece) do
      {:ok, stmts} ->
        stmts

      :error ->
        raise ArgumentError,
              "expected a fragment made of statements, or a chunk written with ~LUA, got: #{inspect(piece, limit: 3)}"
    end
  end

  defp name!(name) when is_binary(name) or (is_atom(name) and name not in [nil, true, false]) do
    string = to_string(name)
    if Lexer.name?(string), do: string, else: raise(ArgumentError, "#{inspect(name)} is not a Lua name")
  end

  defp name!(name), do: raise(ArgumentError, "#{inspect(name)} is not a Lua name")
end
