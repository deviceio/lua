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

  @misplaced "a \#{} hole is inside a Lua string, comment or name; use .. to join strings"

  # Returns `{text_with_placeholders, holes}`, where each hole is
  # `%{quoted, code, line, offset, length, from_end}`. `line` counts from 1 in the
  # text, `offset` is where the placeholder starts, and `from_end` is how many
  # bytes of the text are left where the hole starts.
  def scan(text), do: scan(text, "", [], 1, 0)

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
        raise Lua.CompilerException,
              "line #{line}: \#{ does not close around an Elixir expression. " <>
                "Write \\\#{ for the text itself; the length of a table is written # {...}"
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
  def parse!(text, holes) do
    with {:ok, tokens} <- Lexer.tokenize(text),
         {:ok, tokens} <- place(tokens, holes),
         {:ok, kind, ast} <- Parser.parse_template(tokens) do
      {kind, ast}
    else
      {:error, :misplaced, line} ->
        raise Lua.CompilerException, "line #{line}: #{@misplaced}"

      {:error, _} ->
        # The ordinary parser words lexer and syntax errors best.
        message =
          case Parser.parse(text) do
            {:error, message} -> message
            {:ok, _} -> "the template is not a Lua block or expression"
          end

        raise Lua.CompilerException, message
    end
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
      {_, hole} -> {:error, :misplaced, hole.line}
    end
  end

  # Records where each node was written: the file, and the line in that file.
  def locate(ast, file, first_line) do
    Fill.deep(ast, fn
      %{meta: %Meta{start: %{line: line} = start} = meta} = node ->
        %{node | meta: %{meta | start: Map.merge(start, %{line: line + first_line - 1, file: file})}}

      node ->
        node
    end)
  end
end
