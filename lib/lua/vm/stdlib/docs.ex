defmodule Lua.VM.Stdlib.Docs do
  @moduledoc false
  # The docs of the standard library, made when this module is compiled from the
  # `docs/0` of each module that implements a part of it. Nothing of it is in a
  # state: `Lua.Doc` sets it against a state when it is asked.
  #
  # One row is `{name, arguments, text, options}`. `arguments` is written as the
  # Lua manual writes it, `"s [, i]"`, or a list of those for a function called
  # in more than one way, or `nil` for a value that is not a function. The
  # options are `:differs` (from PUC Lua 5.3), `:partial` and `:limits`, each a
  # sentence, `fs: true` for what needs a file system and `missing: true` for
  # what this library does not have.

  alias Lua.VM.Stdlib
  alias Lua.VM.Stdlib.DocExamples

  @modules [
    Stdlib.BaseDocs,
    Stdlib.String,
    Stdlib.Table,
    Stdlib.Math,
    Stdlib.Utf8,
    Stdlib.Os,
    Stdlib.Debug,
    Stdlib.Io,
    Stdlib.FileNames
  ]

  # The names in a list of arguments, each with whether it is in brackets.
  parse = fn arguments ->
    ~r/\[|\]|[^\[\],\s]+/
    |> Regex.scan(arguments)
    |> Enum.reduce({0, []}, fn
      ["["], {depth, params} -> {depth + 1, params}
      ["]"], {depth, params} -> {depth - 1, params}
      ["..."], acc -> acc
      [name], {depth, params} -> {depth, [%{name: name, optional?: depth > 0} | params]}
    end)
    |> elem(1)
    |> Enum.reverse()
  end

  build = fn {name, arguments, text, options} ->
    # A search reads these too. The doc says only what the function does: the
    # rest is in `status` and `compatibility`.
    notes = for key <- [:differs, :partial, :limits], note = options[key], do: note
    arguments = if arguments, do: List.wrap(arguments), else: []

    compatibility =
      options
      |> Keyword.take([:differs, :partial, :limits])
      |> Map.new()
      |> then(&if options[:fs], do: Map.put(&1, :filesystem, true), else: &1)

    entry = %{
      arities: Enum.map(arguments, &%{arguments: &1, params: parse.(&1)}),
      variadic?: Enum.any?(arguments, &String.contains?(&1, "...")),
      doc: text,
      summary: text,
      examples: List.wrap(DocExamples.get(name)),
      source: :stdlib,
      search: String.downcase(Enum.join([name, text | notes], "\n"), :ascii),
      constant?: arguments == [],
      missing?: options[:missing] == true,
      filesystem?: options[:fs] == true,
      compatibility: compatibility
    }

    {name, entry}
  end

  @entries @modules |> Enum.flat_map(& &1.docs()) |> Map.new(build)

  @doc "Every entry, by the name a script writes."
  @spec entries() :: %{String.t() => map()}
  def entries, do: @entries
end
