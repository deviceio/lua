defmodule Lua.Fragment.Template do
  @moduledoc false
  # Reads the text of a `~LUA` sigil while the Elixir module compiles: finds the
  # `#{}` holes, and parses the rest as Lua with a hole token in the place of
  # each. Text that arrives at runtime never comes through here, so it cannot
  # make a hole.

  alias Lua.AST.Meta
  alias Lua.Fragment.Fill
  alias Lua.Lexer
  alias Lua.Parser

  @operator "a hole cannot stand for an operator. Write one template for each operator you allow"

  # Returns `{text_with_placeholders, holes}`, where each hole is
  # `%{quoted, code, line, offset, length, from_end}`. `line` counts from 1 in the
  # text, `offset` is where the placeholder starts, and `from_end` is how many
  # bytes of the text are left where the hole starts.
  def scan(%{text: text} = site) do
    scan(text, "", [], 1, 0)
  catch
    {:unclosed, rest} -> unclosed!(site, byte_size(text) - byte_size(rest) - 2, rest)
  end

  defp scan(<<"\\\#{", rest::binary>>, out, holes, line, slashes) when rem(slashes, 2) == 0,
    do: scan(rest, out <> "\#{", holes, line, 0)

  defp scan(<<"\#{", rest::binary>>, out, holes, line, _slashes) do
    case take_code(rest, 0) do
      {:ok, code, quoted, rest} ->
        placeholder = placeholder("\#{" <> code <> "}")
        newlines = length(:binary.matches(code, "\n"))
        # A hole over several lines is a name on its first line, then blanks.
        [name | _] = String.split(placeholder, "\n", parts: 2)

        hole = %{
          quoted: quoted,
          code: code,
          line: line,
          offset: byte_size(out),
          length: byte_size(name),
          from_end: byte_size(rest) + byte_size(code) + 3
        }

        scan(rest, out <> placeholder, [hole | holes], line + newlines, 0)

      :error ->
        throw({:unclosed, rest})
    end
  end

  defp scan(<<"\\", rest::binary>>, out, holes, line, slashes), do: scan(rest, out <> "\\", holes, line, slashes + 1)

  defp scan(<<"\n", rest::binary>>, out, holes, line, _), do: scan(rest, out <> "\n", holes, line + 1, 0)
  defp scan(<<byte, rest::binary>>, out, holes, line, _), do: scan(rest, out <> <<byte>>, holes, line, 0)
  defp scan("", out, holes, _line, _), do: {out, Enum.reverse(holes)}

  # Where a hole is written: in the Elixir file, and in the line of the template
  # that an error quotes.
  def position(text, hole, first_line, column) do
    before = binary_part(text, 0, byte_size(text) - hole.from_end)
    lines = String.split(before, "\n")
    at = String.length(List.last(lines)) + 1
    source = text |> String.split("\n") |> Enum.at(length(lines) - 1) |> String.trim_trailing("\r")

    %{
      text: String.trim(hole.code),
      line: first_line + hole.line - 1,
      column: column.(hole.line, at),
      excerpt: source,
      at: at,
      width: hole.length
    }
  end

  @hole_hint "\n\n`\#{` starts a hole of Elixir. A table's length is written `# {...}`, " <>
               "and the text `\#{` itself is written `\\\#{`."

  # No `}` after a `#{` closes it around Elixir. When the braces do pair up, the
  # code between them is at fault, and Elixir's own parser says how.
  @spec unclosed!(map(), non_neg_integer(), binary()) :: no_return()
  defp unclosed!(site, offset, rest) do
    before = binary_part(site.text, 0, offset)
    lines = String.split(before, "\n")
    line = length(lines)
    at = String.length(List.last(lines)) + 1

    with {:ok, code} <- paired(rest, 0, 0) do
      try do
        Code.string_to_quoted!(code,
          line: site.first_line + line - 1,
          column: site.column.(line, at) + 2,
          file: site.file
        )
      rescue
        error in [SyntaxError, TokenMissingError] ->
          reraise %{error | description: error.description <> @hole_hint}, __STACKTRACE__
      end
    end

    raise_at(
      site,
      line,
      at,
      "\#{ does not close around an Elixir expression. " <>
        "Write \\\#{ for the text itself; the length of a table is written # {...}"
    )
  end

  # The bytes up to the `}` that pairs with the hole's brace, counting braces.
  defp paired(rest, at, open) do
    case rest do
      <<_::binary-size(^at), "{", _::binary>> -> paired(rest, at + 1, open + 1)
      <<code::binary-size(^at), "}", _::binary>> when open == 0 -> {:ok, code}
      <<_::binary-size(^at), "}", _::binary>> -> paired(rest, at + 1, open - 1)
      <<_::binary-size(^at), _, _::binary>> -> paired(rest, at + 1, open)
      _ -> :error
    end
  end

  # The shortest prefix ending at a `}` that reads as Elixir.
  defp take_code(rest, from) do
    case :binary.match(rest, "}", scope: {from, byte_size(rest) - from}) do
      {at, 1} ->
        <<code::binary-size(^at), "}", after_hole::binary>> = rest

        case Code.string_to_quoted(code) do
          {:ok, quoted} when quoted != {:__block__, [], []} -> {:ok, code, quoted, after_hole}
          _ -> take_code(rest, at + 1)
        end

      :nomatch ->
        :error
    end
  end

  # Underscores as long as the hole, keeping line breaks, so that positions in
  # the rest of the text do not move.
  defp placeholder(source) do
    case String.split(source, "\n") do
      [only] -> String.duplicate("_", String.length(only))
      [first | rest] -> Enum.join([String.duplicate("_", String.length(first)) | Enum.map(rest, &blank/1)], "\n")
    end
  end

  defp blank(line), do: String.duplicate(" ", String.length(line))

  # Parses scanned text. Returns `{:block | :expr, ast}` or raises.
  #
  # `site` says where the sigil is written, for errors: `%{text, file,
  # first_line, column}`.
  def parse!(scanned, holes, site) do
    with {:ok, tokens} <- Lexer.tokenize_snippet(scanned),
         {:ok, tokens} <- place(tokens, holes),
         {:ok, kind, ast} <- Parser.parse_template(tokens) do
      {kind, ast}
    else
      error ->
        commented_hole!(holes, site)

        case error do
          {:error, :misplaced, hole} -> misplaced!(scanned, hole, holes, site)
          {:error, _} -> syntax_error!(scanned, holes, site)
        end
    end
  end

  # A `}` in an Elixir comment can end a hole, since what stands before it reads
  # as Elixir. What follows is then read as Lua.
  defp commented_hole!(holes, site) do
    hole =
      Enum.find(holes, fn %{code: code} ->
        last = length(String.split(code, "\n"))
        commented?(code, last)
      end)

    if hole do
      raise_at(
        site,
        hole.line,
        hole_column(site.text, hole),
        "this hole ends at a `}` inside its Elixir comment, after `\#{#{hole.code}}`. " <>
          "Take the brace or the comment out of the hole"
      )
    end
  end

  defp commented?(code, last) do
    case Code.string_to_quoted_with_comments(code) do
      {:ok, _, comments} -> Enum.any?(comments, &(&1.line == last))
      _ -> false
    end
  end

  # Raises what the ordinary parser says about a text which is not Lua, at its
  # place in the Elixir file.
  @spec syntax_error!(term(), term(), map()) :: no_return()
  def syntax_error!(scanned, holes, site) do
    case Parser.parse_structured(scanned) do
      {:error, [%{position: position} = error | _]} ->
        {line, column} = if position, do: {position.line, position.column}, else: {1, 1}
        at = written_column(site.text, line, column)

        case operator_hole(scanned, holes) do
          nil -> raise_at(site, line, at, words(error.message, holes))
          hole -> raise_at(site, hole.line, hole_column(site.text, hole), @operator)
        end

      {:ok, _} ->
        raise_at(site, 1, 1, "the template is not a Lua block or expression")
    end
  end

  # What the compiler says about a template that parses, at the `goto` it means
  # when it is about one.
  @spec compile_error!(map(), String.t()) :: no_return()
  def compile_error!(site, message) do
    {line, at} =
      with [_, label] <- Regex.run(~r/no visible label '(\w+)'/, message),
           [{offset, _}] <- Regex.run(~r/\bgoto\s+#{label}\b/, site.text, return: :index) do
        lines = site.text |> binary_part(0, offset) |> String.split("\n")
        {length(lines), String.length(List.last(lines)) + 1}
      else
        _ -> {1, 1}
      end

    raise_at(site, line, at, message)
  end

  # For the `c` modifier, which checks a whole program: a hole would leave part
  # of it unchecked until it runs.
  @spec hole_in_program!(map(), map()) :: no_return()
  def hole_in_program!(site, hole) do
    raise_at(
      site,
      hole.line,
      hole_column(site.text, hole),
      "the c modifier checks a whole program when the module is compiled, so it takes no holes. " <>
        "Drop the c, or for a table's length write `# {...}`"
    )
  end

  # For the `p` modifier, on a template which cannot be compiled with its module.
  @spec not_prepared!(map(), map(), nil | {:error, String.t()}) :: no_return()
  def not_prepared!(site, hole, {:error, reason}),
    do:
      raise_at(
        site,
        hole.line,
        hole_column(site.text, hole),
        "the p modifier: this template does not compile: " <> reason
      )

  def not_prepared!(site, hole, nil) do
    raise_at(
      site,
      hole.line,
      hole_column(site.text, hole),
      "the p modifier takes a template which is compiled with its module: statements which run by " <>
        "themselves, with every hole where a value goes. A hole standing for a statement, a name, " <>
        "a key or something called is compiled each time it runs"
    )
  end

  @spec misplaced!(term(), term(), term(), map()) :: no_return()
  defp misplaced!(scanned, hole, holes, site) do
    around =
      case Lexer.tokenize_snippet(scanned) do
        {:ok, tokens} ->
          tokens
          |> Enum.filter(&(tuple_size(&1) >= 3 and token_offset(&1) <= hole.offset))
          |> List.last()

        _ ->
          nil
      end

    reason =
      case around do
        {:string, _, _} -> in_string(hole)
        {:comment, _, _, _} -> in_comment()
        {:identifier, _, _} -> in_name(scanned, hole, holes)
        _ -> unterminated(scanned, hole)
      end

    raise_at(site, hole.line, hole_column(site.text, hole), reason)
  end

  defp token_offset(token), do: token |> Tuple.to_list() |> List.last() |> Map.fetch!(:byte_offset)

  # A text which does not lex ends inside a string or a comment.
  defp unterminated(scanned, hole) do
    before = binary_part(scanned, 0, hole.offset)
    line = before |> String.split("\n") |> List.last()

    cond do
      String.contains?(line, "--") -> in_comment()
      String.contains?(line, ["\"", "'", "[["]) -> in_string(hole)
      true -> "a hole cannot stand here"
    end
  end

  defp in_string(hole) do
    "a hole cannot be inside a Lua string. Close the string and join: \"text \" .. \#{#{String.trim(hole.code)}}"
  end

  defp in_comment, do: "a hole cannot be inside a comment. Use Lua.Fragment.label/2 to name a piece"

  defp in_name(scanned, hole, holes) do
    prefix = scanned |> binary_part(0, hole.offset) |> then(&Regex.run(~r/[A-Za-z0-9_]*$/, &1)) |> hd()

    prefix =
      if Enum.any?(holes, &(&1.offset < hole.offset and &1.offset >= hole.offset - byte_size(prefix))),
        do: "",
        else: prefix

    before = Enum.find(holes, &(&1.offset + &1.length == hole.offset))
    following = Enum.find(holes, &(&1.offset == hole.offset + hole.length))

    case {before, following} do
      {nil, nil} ->
        example = "\#{\"#{prefix}\#{#{String.trim(hole.code)}}\"}"
        "a hole cannot be part of a name. Build the whole name in Elixir: #{example}"

      {nil, following} ->
        join_holes(hole, following)

      {before, _} ->
        join_holes(before, hole)
    end
  end

  defp join_holes(left, right) do
    joined = "\#{#{String.trim(left.code)} <> #{String.trim(right.code)}}"
    "two holes side by side cannot make one name. Join them in Elixir: #{joined}"
  end

  # `a #{op} b`: a hole between two expressions.
  defp operator_hole(scanned, holes) do
    Enum.find(holes, fn hole ->
      before = binary_part(scanned, 0, hole.offset)
      from = hole.offset + hole.length
      rest = binary_part(scanned, from, byte_size(scanned) - from)

      operand_before?(before) and operand_after?(rest)
    end)
  end

  defp operand_before?(text) do
    Regex.match?(~r/[A-Za-z0-9_\)\]"'][ \t]+$/, text) and
      not Regex.match?(
        ~r/\b(and|or|not|return|then|do|else|if|elseif|while|until|in|local|function|end|repeat)[ \t]+$/,
        text
      )
  end

  defp operand_after?(text) do
    Regex.match?(~r/^[ \t]+[A-Za-z0-9_"']/, text) and
      not Regex.match?(~r/^[ \t]+(and|or|then|do|end|else|elseif|in|until)\b/, text)
  end

  # The parser names token types; say what was written instead.
  defp words(message, holes) do
    message =
      message
      |> String.trim()
      |> String.replace(~r/Expected (:\w+(?::\S+?)?), got (.+)$/, fn whole ->
        [_, expected, got] = Regex.run(~r/Expected (:\w+(?::\S+?)?), got (.+)$/, whole)
        "expected #{token_word(expected)}, got #{token_word(got)}"
      end)
      |> String.replace(~r/^Expected (:\w+(?::\w+)?)$/, fn whole ->
        "expected " <> token_word(String.replace_prefix(whole, "Expected ", ""))
      end)
      |> String.replace_prefix("Expected expression", "expected an expression")

    # A placeholder in a message is the hole as written.
    Enum.reduce(Enum.sort_by(holes, & &1.length, :desc), message, fn hole, message ->
      String.replace(message, String.duplicate("_", hole.length), "\#{#{String.trim(hole.code)}}")
    end)
  end

  @punctuation %{
    "comma" => ",",
    "lparen" => "(",
    "rparen" => ")",
    "lbrace" => "{",
    "rbrace" => "}",
    "lbracket" => "[",
    "rbracket" => "]",
    "semicolon" => ";",
    "colon" => ":",
    "dot" => ".",
    "assign" => "=",
    "double_colon" => "::"
  }

  defp token_word(":eof"), do: "the end of the template"
  defp token_word(":identifier"), do: "a name"
  defp token_word(":delimiter"), do: "a punctuation mark"

  defp token_word(":" <> rest) do
    case String.split(rest, ":", parts: 2) do
      [_type, ":" <> value] -> quoted(value)
      [_type, value] -> quoted(value)
      [type] -> "a " <> type
    end
  end

  defp token_word(other), do: other

  defp quoted(value) do
    value = String.trim(value, "\"")
    "'#{Map.get(@punctuation, value, value)}'"
  end

  # Columns of the scanned text count one less for every `\#{` before them.
  defp written_column(text, line, column) do
    written = written_line(text, line)

    ~r/(?<!\\)(?:\\\\)*\\\#\{/u
    |> Regex.scan(written, return: :index)
    |> Enum.reduce(column, fn [{at, length} | _], column ->
      escape = String.length(binary_part(written, 0, at + length - 3)) + 1
      if escape < column, do: column + 1, else: column
    end)
  end

  defp written_line(text, line), do: text |> String.split("\n") |> Enum.at(line - 1, "") |> String.trim_trailing("\r")

  defp hole_column(text, hole) do
    before = binary_part(text, 0, byte_size(text) - hole.from_end)
    (before |> String.split("\n") |> List.last() |> String.length()) + 1
  end

  defp raise_at(site, line, at, reason) do
    source = written_line(site.text, line)
    file_line = site.first_line + line - 1
    column = site.column.(line, at)
    number = file_line |> Integer.to_string() |> String.pad_leading(4)
    indent = source |> String.slice(0, at - 1) |> String.replace(~r/[^\t]/u, " ")
    gutter = String.duplicate(" ", String.length(number))

    message =
      "#{site.file}:#{file_line}:#{column}: #{reason}\n\n#{number} │ #{source}\n#{gutter}   #{indent}^"

    raise Lua.CompilerException, template: message, file: site.file, line: file_line, column: column
  end

  # Replaces the identifier token made by each placeholder with a hole token.
  defp place(tokens, holes) do
    wanted = holes |> Enum.with_index() |> Map.new(fn {hole, i} -> {hole.offset, {i, hole}} end)

    {tokens, left} =
      Enum.map_reduce(tokens, wanted, fn
        {:identifier, "_" <> _ = name, pos} = token, left ->
          case Map.fetch(left, pos.byte_offset) do
            {:ok, {i, %{length: length}}} when byte_size(name) == length ->
              {{:hole, i, pos}, Map.delete(left, pos.byte_offset)}

            _ ->
              {token, left}
          end

        token, left ->
          {token, left}
      end)

    case Enum.min_by(Map.values(left), &elem(&1, 0), fn -> nil end) do
      nil -> {:ok, tokens}
      {_, hole} -> {:error, :misplaced, hole}
    end
  end

  # Records where each node was written: the file, and the line in that file as
  # `:file_line`. `:line` stays the line of the template's own text, which is all
  # a script may see.
  def locate(ast, file, first_line) do
    Fill.deep(ast, fn
      %{meta: %Meta{start: %{line: line} = start} = meta} = node ->
        %{node | meta: %{meta | start: Map.merge(start, %{file_line: line + first_line - 1, file: file})}}

      node ->
        node
    end)
  end
end
