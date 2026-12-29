defmodule Lua.Doc do
  @moduledoc """
  The documentation of one Elixir function that Lua code can call.

  `Lua.docs/1` returns these for a Lua state, and `Lua.API.docs/2` for a module,
  both sorted by `name`. They are built from the `@doc` and the argument names of
  `deflua` functions.

  ## Fields

    * `:name` - what a script calls, such as `"docs.search"`
    * `:signature` - the name with its arguments, such as
      `"docs.search(query [, limit])"`. A function with several arities has one
      line for each
    * `:params` - the arguments in order, each a `%{name: name, optional?: boolean}`.
      With several arities they are those of the longest one
    * `:variadic?` - whether it takes any number of arguments
    * `:doc` - the text of `@doc`, as markdown, or `nil` when there is none
    * `:summary` - the first paragraph of `:doc`, or `nil`
    * `:examples` - the code of each fenced block of `:doc` marked `lua`
    * `:status` - `:sandboxed` when `Lua.sandbox/2` has blocked the function on
      this state, otherwise `:available`
  """

  @enforce_keys [:name, :signature]
  defstruct [
    :name,
    :signature,
    :doc,
    :summary,
    params: [],
    variadic?: false,
    examples: [],
    status: :available
  ]

  @type param :: %{name: String.t(), optional?: boolean()}

  @type t :: %__MODULE__{
          name: String.t(),
          signature: String.t(),
          params: [param()],
          variadic?: boolean(),
          doc: String.t() | nil,
          summary: String.t() | nil,
          examples: [String.t()],
          status: :available | :sandboxed
        }

  @typep entry :: %{
           name: atom(),
           arities: [[param()]],
           variadic?: boolean(),
           doc: String.t() | nil
         }

  # One function head of a module, as `deflua` saw it, in the order written.
  @doc false
  @spec capture(module(), atom(), [param()]) :: :ok
  def capture(module, name, params) do
    doc =
      case Module.get_attribute(module, :doc) do
        {_line, doc} -> doc
        nil -> nil
      end

    variadic? = Module.get_attribute(module, :variadic) == true

    Module.put_attribute(module, :lua_api_head, {name, params, variadic?, doc})
  end

  # What a module keeps: one entry for each name that is not hidden.
  @doc false
  @spec entries([{atom(), [param()], boolean(), String.t() | false | nil}]) :: [entry()]
  def entries(heads) do
    heads
    |> Enum.group_by(&elem(&1, 0))
    |> Enum.sort()
    |> Enum.flat_map(fn {name, heads} -> entry(name, heads) end)
  end

  defp entry(name, heads) do
    # The clauses of one arity are one Elixir function, and `@doc false` on any
    # of them hides it.
    hidden = MapSet.new(for {_, params, _, false} <- heads, do: length(params))

    case Enum.reject(heads, &(length(elem(&1, 1)) in hidden)) do
      [] ->
        []

      visible ->
        variadic? = Enum.any?(visible, &elem(&1, 2))
        # In the order written, and never the text of a hidden arity.
        doc = Enum.find_value(visible, fn {_, _, _, doc} -> doc end)

        arities =
          if variadic? do
            [[]]
          else
            visible
            |> Enum.group_by(&length(elem(&1, 1)))
            |> Enum.sort()
            |> Enum.map(fn {_arity, clauses} -> merge_clauses(clauses) end)
          end

        [%{name: name, arities: arities, variadic?: variadic?, doc: doc}]
    end
  end

  # Each argument takes the first name any clause of the arity gives it.
  defp merge_clauses(clauses) do
    clauses
    |> Enum.map(&elem(&1, 1))
    |> Enum.zip_with(fn choices ->
      %{
        name: Enum.find_value(choices, & &1.name),
        optional?: Enum.any?(choices, & &1.optional?)
      }
    end)
    |> Enum.with_index(1)
    |> Enum.map(fn {param, position} -> %{param | name: param.name || "arg#{position}"} end)
  end

  @doc false
  @spec of_module(module(), [String.t()]) :: [t()]
  def of_module(module, scope) do
    module
    |> module_entries()
    |> Enum.map(&build(&1, scope))
    |> Enum.sort_by(& &1.name)
  end

  # `apis` is newest first, `{{module, scope}, blocked_before}`, and `blocked`
  # the paths `Lua.sandbox/2` has blocked, newest first.
  @doc false
  @spec of_state([{{module(), [String.t()]}, non_neg_integer()}], [list()]) :: [t()]
  def of_state(apis, blocked) do
    blocked_count = length(blocked)

    apis
    |> Enum.reverse()
    |> Enum.reduce(%{}, fn {{module, scope}, blocked_before}, docs ->
      loaded =
        Map.new(module_entries(module), fn entry ->
          {scope ++ [Atom.to_string(entry.name)], {build(entry, scope), blocked_before}}
        end)

      docs |> drop_replaced(module, scope) |> Map.merge(loaded)
    end)
    |> Enum.map(fn {path, {doc, blocked_before}} ->
      # Only what was blocked after the load: loading a function puts it back.
      newer = Enum.take(blocked, max(blocked_count - blocked_before, 0))
      if Enum.any?(newer, &blocks?(&1, path)), do: %{doc | status: :sandboxed}, else: doc
    end)
    |> Enum.sort_by(& &1.name)
  end

  defp blocks?(blocked, path) do
    List.starts_with?(path, blocked |> List.wrap() |> Enum.map(&to_string/1))
  end

  # What `Lua.load_api/3` does to the functions loaded before: a scope gets a
  # new table, and without one each function replaces the global of its name,
  # with all that a table of that name held.
  defp drop_replaced(docs, module, []) do
    names = MapSet.new(module.__lua_functions__(), fn {name, _, _} -> Atom.to_string(name) end)

    Map.reject(docs, fn {[global | _], _} -> global in names end)
  end

  defp drop_replaced(docs, _module, scope) do
    Map.reject(docs, fn {path, _} -> List.starts_with?(path, scope) end)
  end

  # A module compiled by an earlier version of this library keeps no docs.
  defp module_entries(module) do
    if function_exported?(module, :__lua_api_docs__, 0), do: module.__lua_api_docs__(), else: []
  end

  defp build(entry, scope) do
    name = Enum.join(scope ++ [Atom.to_string(entry.name)], ".")

    %__MODULE__{
      name: name,
      signature: Enum.map_join(entry.arities, "\n", &signature(name, &1, entry.variadic?)),
      params: params(entry.arities),
      variadic?: entry.variadic?,
      doc: entry.doc,
      summary: summary(entry.doc),
      examples: examples(entry.doc)
    }
  end

  defp signature(name, _params, true), do: "#{name}(...)"
  defp signature(name, params, false), do: "#{name}(#{arguments(params, "")})"

  # As the Lua manual writes them: `a [, b [, c]]`, and `[a,] b` for an optional
  # argument with a required one after it.
  defp arguments([], _separator), do: ""

  defp arguments([%{optional?: false, name: name} | rest], separator) do
    separator <> name <> arguments(rest, ", ")
  end

  defp arguments([%{name: name} | rest] = params, separator) do
    cond do
      Enum.any?(params, &(not &1.optional?)) -> separator <> "[#{name},] " <> arguments(rest, "")
      separator == "" -> "[#{name}#{arguments(rest, ", ")}]"
      true -> " [, #{name}#{arguments(rest, ", ")}]"
    end
  end

  # The longest arity's arguments. Those a shorter arity goes without are
  # optional.
  defp params(arities) do
    fewest = arities |> Enum.map(fn params -> Enum.count(params, &(not &1.optional?)) end) |> Enum.min()
    longest = List.last(arities)

    case arities do
      [_] ->
        longest

      _ ->
        longest
        |> Enum.with_index()
        |> Enum.map(fn {param, index} -> %{param | optional?: param.optional? or index >= fewest} end)
    end
  end

  defp summary(nil), do: nil

  defp summary(doc) do
    doc |> String.trim() |> String.split(~r/\r?\n[ \t]*\r?\n/, parts: 2) |> hd() |> String.trim_trailing()
  end

  defp examples(nil), do: []

  defp examples(doc) do
    # A fenced block marked `lua`, with the indentation of its opening fence.
    fence = ~r/^([ \t]*)```[ \t]*lua[ \t]*\r?\n(.*?)^[ \t]*```[ \t]*\r?$/ms

    for [indent, code] <- Regex.scan(fence, doc, capture: :all_but_first) do
      String.replace(code, Regex.compile!("^" <> indent, "m"), "")
    end
  end
end
