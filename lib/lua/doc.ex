defmodule Lua.Doc do
  @moduledoc """
  The documentation of one Elixir function that Lua code can call.

  `Lua.docs/1` returns these for a Lua state, and `Lua.API.docs/2` for a module,
  both sorted by `name`. They are built from the `@doc` and the argument names of
  `deflua` functions.

  ## Fields

    * `:name` - what a script calls, such as `"docs.search"`
    * `:signatures` - one for each arity, shortest first. Each holds
      `:signature`, the name with that arity's arguments, such as
      `"docs.search(query [, limit])"`, and `:params`, its arguments in order,
      each a `%{name: name, optional?: boolean}`
    * `:variadic?` - whether it takes any number of arguments
    * `:doc` - the text of `@doc`, as markdown, or `nil` when there is none
    * `:summary` - the first paragraph of `:doc` on one line, or `nil`
    * `:examples` - the code of each fenced block of `:doc` marked `lua`
    * `:status` - `:sandboxed` when `Lua.sandbox/2` has blocked the function on
      this state, otherwise `:available`
  """

  alias Lua.VM.State

  @enforce_keys [:name, :signatures]
  defstruct [
    :name,
    :signatures,
    :doc,
    :summary,
    variadic?: false,
    examples: [],
    status: :available
  ]

  @type param :: %{name: String.t(), optional?: boolean()}

  @type signature :: %{signature: String.t(), params: [param()]}

  @type t :: %__MODULE__{
          name: String.t(),
          signatures: [signature(), ...],
          variadic?: boolean(),
          doc: String.t() | nil,
          summary: String.t() | nil,
          examples: [String.t()],
          status: :available | :sandboxed
        }

  # What a module keeps for one function. All that can be worked out from `@doc`
  # and the heads is worked out when the module is compiled, so that reading it
  # costs the same however it is read.
  @typedoc false
  @type entry :: %{
          arities: [%{arguments: String.t(), params: [param()]}],
          variadic?: boolean(),
          doc: String.t() | nil,
          summary: String.t() | nil,
          examples: [String.t()],
          search: String.t()
        }

  # A value `Lua.load_api/3` set, and, once `Lua.sandbox/2` has blocked it, each
  # path blocked with the function put there. All are kept: a saved table brings
  # back the function which was in it when it was saved.
  @typedoc false
  @type loaded :: term() | {:blocked, term(), [{[String.t()], term()}]}

  # The API modules loaded into a state, newest first, with what each set.
  @typedoc false
  @type api :: {{module(), [String.t()]}, %{optional(String.t()) => loaded()}}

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
  @spec entries([{atom(), [param()], boolean(), String.t() | false | nil}]) :: %{optional(String.t()) => entry()}
  def entries(heads) do
    heads
    |> Enum.group_by(&elem(&1, 0))
    |> Enum.flat_map(fn {name, heads} -> entry(name, heads) end)
    |> Map.new()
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

        entry = %{
          arities: Enum.map(arities, &%{arguments: arguments(&1, variadic?), params: &1}),
          variadic?: variadic?,
          doc: doc,
          summary: summary(doc),
          examples: examples(doc),
          search: String.downcase(doc || "", :ascii)
        }

        [{Atom.to_string(name), entry}]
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
    |> Enum.map(fn {name, entry} -> build(Enum.join(scope ++ [name], "."), entry, :available) end)
    |> Enum.sort_by(& &1.name)
  end

  @doc false
  @spec of_state(State.t()) :: [t()]
  def of_state(state) do
    Enum.map(listed(state), fn {name, entry, status} -> build(name, entry, status) end)
  end

  # What a script can call by now, sorted by name. The work is in proportion to
  # `count/1`.
  @doc false
  @spec listed(State.t()) :: [{String.t(), entry(), :available | :sandboxed}]
  def listed(%{cold: %{apis: apis}} = state) do
    apis
    |> Enum.reduce(%{}, fn {{module, scope}, records}, found ->
      entries = module_entries(module)

      Enum.reduce(records, found, fn {function, record}, found ->
        path = scope ++ [function]

        with false <- Map.has_key?(found, path),
             status when status != nil <- status(state, path, record),
             %{^function => entry} <- entries do
          Map.put(found, path, {Enum.join(path, "."), entry, status})
        else
          _ -> found
        end
      end)
    end)
    |> Map.values()
    |> Enum.sort_by(&elem(&1, 0))
  end

  # One function by the name a script calls it, without reading the others.
  @doc false
  @spec lookup(State.t(), String.t()) :: {String.t(), entry(), :available | :sandboxed} | nil
  def lookup(%{cold: %{apis: apis}} = state, name) do
    Enum.find_value(apis, fn {{module, scope}, records} ->
      prefix = Enum.map_join(scope, &(&1 <> "."))
      size = byte_size(prefix)

      with <<^prefix::binary-size(^size), function::binary>> <- name,
           %{^function => record} <- records,
           status when status != nil <- status(state, scope ++ [function], record),
           %{^function => entry} <- module_entries(module) do
        {name, entry, status}
      else
        _ -> nil
      end
    end)
  end

  # How many functions `listed/1` looks at.
  @doc false
  @spec count(State.t()) :: non_neg_integer()
  def count(%{cold: %{apis: apis}}), do: Enum.reduce(apis, 0, fn {_, records}, sum -> sum + map_size(records) end)

  # Remembers what `Lua.load_api/3` has just set, which is how a later replacement
  # or removal is told apart. A scope's table is new at this point, so it holds
  # nothing else and is kept as it is. Among the globals the module's own are
  # picked out.
  @doc false
  @spec record([api()], State.t(), module(), [String.t()]) :: [api()]
  def record(apis, state, module, scope) do
    records = table_data(state, scope)
    records = if scope == [], do: Map.take(records, Map.keys(module_entries(module))), else: records
    key = {module, scope}

    [{key, records} | List.keydelete(apis, key, 0)]
  end

  # Marks what `Lua.sandbox/2` blocks, given the state before and after it put its
  # function at `path`. What a script could not call before the block is dropped.
  @doc false
  @spec block([api()], State.t(), State.t(), [String.t()]) :: [api()]
  def block(apis, before, blocked, path) do
    stub = value_at(blocked, path)

    Enum.map(apis, fn {{_, scope} = key, records} ->
      marked =
        Enum.reduce(records, records, fn {function, record}, records ->
          function_path = scope ++ [function]

          cond do
            not List.starts_with?(function_path, path) ->
              records

            status(before, function_path, record) ->
              {value, blocks} = unblocked(record)
              Map.put(records, function, {:blocked, value, [{path, stub} | blocks]})

            true ->
              Map.delete(records, function)
          end
        end)

      {key, marked}
    end)
  end

  defp unblocked({:blocked, value, blocks}), do: {value, blocks}
  defp unblocked(value), do: {value, []}

  # `nil` when the path holds something else by now: the host or the script
  # replaced or removed the function.
  defp status(state, path, {:blocked, value, blocks}) do
    cond do
      value_at(state, path) === value -> :available
      Enum.any?(blocks, fn {path, stub} -> value_at(state, path) === stub end) -> :sandboxed
      true -> nil
    end
  end

  defp status(state, path, value), do: if(value_at(state, path) === value, do: :available)

  # Raw reads: what a metamethod would supply is not the function loaded.
  defp value_at(state, path) do
    {scope, [key]} = Enum.split(path, -1)
    Map.get(table_data(state, scope), key)
  end

  defp table_data(state, []), do: State.globals(state)

  defp table_data(state, [global | rest]) do
    value = State.get_global(state, global)

    rest
    |> Enum.reduce(value, fn key, value -> Map.get(data(state, value), key) end)
    |> then(&data(state, &1))
  end

  defp data(state, {:tref, _} = table), do: State.get_table(state, table).data
  defp data(_state, _value), do: %{}

  # A module compiled by an earlier version of this library keeps no docs. One
  # which the VM has not loaded yet is loaded to ask.
  defp module_entries(module) do
    if Code.ensure_loaded?(module) and function_exported?(module, :__lua_api_docs__, 0),
      do: module.__lua_api_docs__(),
      else: %{}
  end

  defp build(name, entry, status) do
    %__MODULE__{
      name: name,
      signatures: signatures(name, entry),
      variadic?: entry.variadic?,
      doc: entry.doc,
      summary: entry.summary,
      examples: entry.examples,
      status: status
    }
  end

  @doc false
  @spec signatures(String.t(), entry()) :: [signature()]
  def signatures(name, entry) do
    Enum.map(entry.arities, &%{signature: "#{name}(#{&1.arguments})", params: &1.params})
  end

  defp arguments(_params, true), do: "..."
  defp arguments(params, false), do: arguments(params, "")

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

  defp summary(nil), do: nil

  defp summary(doc) do
    doc
    |> String.trim()
    |> String.split(~r/\r?\n[ \t]*\r?\n/, parts: 2)
    |> hd()
    |> String.trim_trailing()
    |> String.replace(~r/[ \t]*\r?\n[ \t]*/, " ")
  end

  defp examples(nil), do: []
  defp examples(doc), do: doc |> String.split("\n") |> blocks([])

  # The fenced blocks, in order. A fence of any language is read to its end, so
  # that one shown inside another is not taken for an example.
  defp blocks([], found), do: Enum.reverse(found)

  defp blocks([line | rest], found) do
    case Regex.run(~r/^([ \t]*)(?:(`{3,})([^`]*)|(~{3,})(.*?))\r?$/s, line) do
      nil -> blocks(rest, found)
      [_, indent, fence, info] -> block(rest, indent, fence, info, found)
      [_, indent, "", "", fence, info] -> block(rest, indent, fence, info, found)
    end
  end

  defp block(lines, indent, fence, info, found) do
    case Enum.split_while(lines, &(not closes?(&1, fence))) do
      # Never closed, so not a block.
      {_, []} ->
        blocks(lines, found)

      {code, [_closing | rest]} ->
        if lua?(info) do
          code = Enum.map_join(code, &(String.replace_prefix(&1, indent, "") <> "\n"))
          blocks(rest, [code | found])
        else
          blocks(rest, found)
        end
    end
  end

  defp closes?(line, <<mark, _::binary>> = fence) do
    line = String.trim(line)
    String.starts_with?(line, fence) and line == String.duplicate(<<mark>>, byte_size(line))
  end

  defp lua?(info) do
    info |> String.trim() |> String.split(~r/[\s{,]/, parts: 2) |> hd() |> String.downcase() == "lua"
  end
end
