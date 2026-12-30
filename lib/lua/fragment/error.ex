defmodule Lua.Fragment.Error do
  @moduledoc """
  A `~LUA` template or a `Lua.Fragment` could not be made into a program.

  Two things raise it: a value that has no Lua form, put in a `\#{}` hole, and
  pieces that are each legal Lua but not together, such as a `break` that ended
  up outside a loop.

    * `:reason` - what is wrong, in words
    * `:value` - the value that could not be used, if one was
    * `:hole` - the text of the hole, such as `"options"`
    * `:path` - the way from the hole to the value, such as `["options", :pid]`
    * `:file`, `:line` and `:column` - where the hole, or the statement, is
      written, when known
    * `:excerpt` - for a hole, the line of the template, with the column and
      width of the hole in it
    * `:label` - the name given with `Lua.Fragment.label/2`, if any
  """

  defexception [:reason, :value, :hole, :path, :file, :line, :column, :excerpt, :label]

  @type t :: %__MODULE__{
          reason: String.t(),
          value: term(),
          hole: String.t() | nil,
          path: [term()] | nil,
          file: String.t() | nil,
          line: pos_integer() | nil,
          column: pos_integer() | nil,
          excerpt: {String.t(), pos_integer(), pos_integer()} | nil,
          label: term()
        }

  @excerpt_width 160

  @impl Exception
  def message(%__MODULE__{} = error) do
    headline = headline(error)

    details =
      [
        error.hole && "    hole:  \#{#{error.hole}}#{path(error.path)}",
        error.label && "    step:  #{if is_binary(error.label), do: error.label, else: inspect(error.label)}",
        location(error)
      ]

    Enum.join([headline | Enum.filter(details, & &1)] ++ excerpt(error), "\n")
  end

  defp headline(%{path: nil, reason: reason}), do: reason

  # Lua where a value goes is shown as the Lua it is.
  defp headline(%{value: %struct{} = value, reason: "statements cannot stand where a value goes"})
       when struct in [Lua.Fragment, Lua.Chunk] do
    case Lua.Fragment.Preview.lines(value) do
      {:ok, line, 1} -> "cannot put the statements `#{line}` where a value goes"
      {:ok, line, count} -> "cannot put #{count} lines of statements, `#{line}` and on, where a value goes"
      :error -> "cannot put statements where a value goes"
    end
  end

  defp headline(%{value: value, reason: reason}), do: "cannot put #{shown(value)} in a Lua template: #{reason}"

  # A struct Lua may not see is named, and its fields are left out.
  defp shown(%module{} = value) when module not in [Lua.Fragment, Lua.Program] do
    if Lua.Encoder.impl_for(value),
      do: inspect(value, limit: 5, printable_limit: 60),
      else: "a %#{inspect(module)}{} struct"
  end

  defp shown(value), do: inspect(value, limit: 5, printable_limit: 60)

  # The template's line with the hole underlined, as parse errors show theirs. A
  # long line is cut to the part around the hole.
  defp excerpt(%{excerpt: {source, at, width}, line: line}) do
    {source, at, width} = window(source, at, width)
    number = line |> Integer.to_string() |> String.pad_leading(4)
    # Tabs stay, so that the marks are under the hole however wide a tab is.
    indent = source |> String.slice(0, at - 1) |> String.replace(~r/[^\t]/u, " ")
    gutter = String.duplicate(" ", String.length(number))

    ["", "#{number} │ #{source}", "#{gutter}   #{indent}#{String.duplicate("^", width)}"]
  end

  defp excerpt(_), do: []

  defp window(source, at, width) do
    if String.length(source) <= @excerpt_width do
      {source, at, width}
    else
      from = max(at - div(@excerpt_width, 2), 0)
      cut = String.slice(source, from, @excerpt_width)
      before = if from > 0, do: "... ", else: ""
      rest = if from + @excerpt_width < String.length(source), do: " ...", else: ""
      at = at - from

      {before <> cut <> rest, at + String.length(before), min(width, @excerpt_width - at + 1)}
    end
  end

  defp path([root, _ | _] = path) do
    full = Enum.reduce(tl(path), to_string(root), &segment/2)
    "   at " <> if String.length(full) > 80, do: String.slice(full, 0, 77) <> "...", else: full
  end

  defp path(_), do: ""

  defp segment(key, acc) when is_integer(key), do: "#{acc}[#{key}]"

  # A key is data, and the message is text.
  defp segment(key, acc) when is_atom(key) or is_binary(key) do
    if String.valid?(to_string(key)), do: "#{acc}.#{key}", else: "#{acc}[#{inspect(key)}]"
  end

  defp segment(key, acc), do: "#{acc}[#{inspect(key)}]"

  defp location(%{line: nil}), do: nil
  defp location(%{file: nil, line: line}), do: "    in:    line #{line}"
  defp location(%{file: file, line: line, column: nil}), do: "    in:    #{file}:#{line}"
  defp location(%{file: file, line: line, column: column}), do: "    in:    #{file}:#{line}:#{column}"
end
