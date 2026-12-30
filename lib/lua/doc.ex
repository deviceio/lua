defmodule Lua.Doc do
  @moduledoc """
  The documentation of one function or constant that Lua code can call.

  `Lua.docs/1` returns these for a Lua state, and `Lua.API.docs/2` for a module,
  both sorted by `name`. Those of your functions are built from the `@doc` and
  the argument names of `deflua` functions. Those of the standard library are
  written beside its implementation, and are plain text.

  ## Fields

    * `:name` - what a script calls, such as `"docs.search"`
    * `:signatures` - one for each arity, shortest first. Each holds
      `:signature`, the name with that arity's arguments, such as
      `"docs.search(query [, limit])"`, and `:params`, its arguments in order,
      each a `%{name: name, optional?: boolean}`
    * `:variadic?` - whether it takes any number of arguments
    * `:doc` - the text of `@doc`, as markdown, or `nil` when there is none
    * `:summary` - the first paragraph of `:doc` on one line, or `nil`
    * `:examples` - Lua that shows the function at work. For yours, the code of
      each fenced block of `:doc` marked `lua`. For the standard library, one
      short example, where each `-->` comment is a line it prints; there is none
      for most of what the library does not have
    * `:status` - what the state does with the name: `:available`, `:sandboxed`
      when the sandbox has closed it, `:removed` when the host or a script took
      it away, or `:unavailable` when the library does not have it or it needs a
      file system and the state has none
    * `:source` - whose it is. `:host` is an Elixir function the host provides,
      `:stdlib` the standard library's, and `:script` a Lua function, or another
      of the library's functions, put under a standard library name. A plain
      value put under such a name says nothing of who put it, and stays
      `:stdlib`, with a `:doc` which says it was changed
    * `:compatibility` - for the standard library only, with the keys that apply:
      `:differs`, how it differs from PUC Lua 5.3; `:partial`, what part of it is
      missing; `:limits`; `:filesystem`, `true` when it needs a file system; and
      `:default_sandbox`, `:blocked` when `Lua.new/1` closes it unless told
      otherwise
  """

  alias Lua.VM.Defaults
  alias Lua.VM.State
  alias Lua.VM.Stdlib.Docs
  alias Lua.VM.Stdlib.Io

  @enforce_keys [:name, :signatures]
  defstruct [
    :name,
    :signatures,
    :doc,
    :summary,
    variadic?: false,
    examples: [],
    status: :available,
    source: :host,
    compatibility: %{}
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
          status: status(),
          source: :stdlib | :host | :script,
          compatibility: compatibility()
        }

  @type status :: :available | :sandboxed | :removed | :unavailable

  @type compatibility :: %{
          optional(:differs) => String.t(),
          optional(:partial) => String.t(),
          optional(:limits) => String.t(),
          optional(:filesystem) => true,
          optional(:default_sandbox) => :blocked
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

  # What a script can call or could, sorted by name: the functions of the loaded
  # APIs and the standard library. The work is in proportion to `count/1`.
  @doc false
  @spec listed(State.t()) :: [{String.t(), entry(), status()}]
  def listed(state) do
    host = loaded(state)
    hidden = hidden(state)
    base = Defaults.base_state()

    stdlib =
      for {name, entry} <- Docs.entries(), not Map.has_key?(host, name), not MapSet.member?(hidden, name) do
        builtin(state, base, name, entry)
      end

    Enum.sort_by(Map.values(host) ++ stdlib, &elem(&1, 0))
  end

  defp loaded(%{cold: %{apis: apis}} = state) do
    Enum.reduce(apis, %{}, fn {{module, scope}, records}, found ->
      entries = module_entries(module)

      Enum.reduce(records, found, fn {function, record}, found ->
        path = scope ++ [function]
        name = Enum.join(path, ".")

        with false <- Map.has_key?(found, name),
             status when status != nil <- status(state, path, record),
             %{^function => entry} <- entries do
          Map.put(found, name, {name, entry, status})
        else
          _ -> found
        end
      end)
    end)
  end

  # The names which hold a function its API module keeps out of the docs. One
  # put over a standard library function is not listed under that name either.
  defp hidden(%{cold: %{apis: apis}} = state) do
    MapSet.new(
      for {{module, scope}, records} <- apis,
          {function, _} <- hidden_functions(module),
          holds?(state, scope, records, function) do
        Enum.join(scope ++ [function], ".")
      end
    )
  end

  # The same for one name, without walking any module's functions.
  defp hidden?(%{cold: %{apis: apis}} = state, name) do
    Enum.any?(apis, fn {{module, scope}, records} ->
      prefix = Enum.map_join(scope, &(&1 <> "."))
      size = byte_size(prefix)

      case name do
        <<^prefix::binary-size(^size), function::binary>> ->
          is_map_key(hidden_functions(module), function) and holds?(state, scope, records, function)

        _ ->
          false
      end
    end)
  end

  defp holds?(state, scope, records, function) do
    case records do
      %{^function => record} -> status(state, scope ++ [function], record) != nil
      _ -> false
    end
  end

  # A module of an earlier version keeps no docs, and hides nothing.
  defp hidden_functions(module) do
    if Code.ensure_loaded?(module) and function_exported?(module, :__lua_api_hidden__, 0),
      do: module.__lua_api_hidden__(),
      else: %{}
  end

  @doc false
  @spec lookup(State.t(), String.t()) :: {String.t(), entry(), status()} | nil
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
    end) || lookup_builtin(state, name)
  end

  defp lookup_builtin(state, name) do
    case Docs.entries() do
      %{^name => entry} ->
        if not hidden?(state, name), do: builtin(state, Defaults.base_state(), name, entry)

      _ ->
        nil
    end
  end

  # A method of files has no global name to look at.
  defp builtin(state, _base, "file:" <> method = name, entry) do
    cond do
      # The methods are the `io` library's: a script without it has no file.
      stubbed?(state, ["io"]) -> {name, entry, :sandboxed}
      state.cold.files == nil -> {name, entry, :unavailable}
      value_at(state, ["io"]) == nil -> {name, entry, :removed}
      value = file_method(state, method) -> file_method(name, entry, value)
      true -> {name, entry, :removed}
    end
  end

  defp builtin(state, base, name, entry) do
    path = String.split(name, ".")
    value = value_at(state, path)
    no_files? = entry.filesystem? and state.cold.files == nil
    stubbed? = stubbed?(state, path)
    own? = value != nil and (stubbed? or own?(value, base, name, path))

    cond do
      entry.missing? and (value == nil or own?) ->
        {name, entry, :unavailable}

      stubbed? ->
        {name, entry, :sandboxed}

      value == nil ->
        {name, entry, if(no_files?, do: :unavailable, else: :removed)}

      own? or (entry.constant? and configured?(name, value)) ->
        {name, entry, if(no_files?, do: :unavailable, else: :available)}

      true ->
        {name, replaced(name, entry, value), :available}
    end
  end

  # What a script gets for `file:name` now.
  defp file_method(state, method) do
    case state.metatables do
      %{"FILE*" => metatable} -> data(state, data(state, metatable)["__index"])[method]
      _ -> nil
    end
  end

  defp file_method(name, entry, value) do
    if value === Io.reference(name),
      do: {name, entry, :available},
      else: {name, replaced(name, entry, value), :available}
  end

  # A constant which a state has its own value of: the host sets the search
  # path, and each filesystem makes its own three streams.
  defp configured?("package.path", value), do: is_binary(value)
  defp configured?("io." <> stream, {:udref, _}), do: stream in ["stdin", "stdout", "stderr"]
  defp configured?(_name, _value), do: false

  defp own?(value, base, name, path) do
    value === value_at(base, path) or (name in Lua.Sandbox.file_functions() and value === Io.reference(name))
  end

  # Whether the name, or the library it is in, holds what `Lua.sandbox/2` put.
  defp stubbed?(%{cold: %{sandbox_stubs: []}}, _path), do: false

  defp stubbed?(%{cold: %{sandbox_stubs: stubs}} = state, path) do
    Enum.any?(1..length(path), fn size ->
      value = value_at(state, Enum.take(path, size))
      value != nil and Enum.any?(stubs, &(&1 === value))
    end)
  end

  # What a name of the standard library is when it holds something else. Only a
  # function tells who put it there: a plain value leaves the entry the
  # library's, and says that it was changed.
  defp replacement({:native_func, fun}) do
    case Atom.to_string(Function.info(fun)[:module]) do
      "Elixir.Lua.VM." <> _ -> {:script, "Another function of the library was put under this name."}
      _ -> {:host, "A function of the host was put under this name."}
    end
  end

  defp replacement({kind, _, _}) when kind in [:lua_closure, :compiled_closure],
    do: {:script, "Not the standard library's: Lua code put its own function under this name."}

  defp replacement(_value),
    do: {:stdlib, "Not the standard library's value: the host or a script put its own under this name."}

  defp replaced(name, entry, value) do
    function? =
      match?({:native_func, _}, value) or match?({kind, _, _} when kind in [:lua_closure, :compiled_closure], value)

    {source, doc} = replacement(value)

    %{
      entry
      | arities: if(function?, do: [%{arguments: "...", params: []}], else: []),
        variadic?: function?,
        doc: doc,
        summary: doc,
        search: String.downcase(name <> "\n" <> doc, :ascii),
        constant?: not function?,
        source: source,
        examples: [],
        compatibility: %{}
    }
  end

  @doc false
  # How many functions `listed/1` looks at.
  @spec count(State.t()) :: non_neg_integer()
  def count(%{cold: %{apis: apis}}) do
    Enum.reduce(apis, map_size(Docs.entries()), fn {_, records}, sum -> sum + map_size(records) end)
  end

  @doc false
  # What the entry says of itself, with whether `Lua.new/0` closes the name.
  @spec compatibility(String.t(), entry()) :: compatibility()
  def compatibility(name, %{source: :stdlib, compatibility: compatibility}) do
    path = String.split(name, ".")

    if Enum.any?(Defaults.names(), &List.starts_with?(path, &1)) do
      Map.put(compatibility, :default_sandbox, :blocked)
    else
      compatibility
    end
  end

  def compatibility(_name, _entry), do: %{}

  @doc false
  @spec source(entry()) :: :stdlib | :host | :script
  def source(entry), do: Map.get(entry, :source, :host)

  @doc false
  @spec record([api()], State.t(), module(), [String.t()]) :: [api()]
  def record(apis, state, module, scope) do
    records = table_data(state, scope)
    records = if scope == [], do: Map.take(records, functions(module)), else: records
    key = {module, scope}

    [{key, records} | List.keydelete(apis, key, 0)]
  end

  defp functions(module), do: Enum.map(module.__lua_functions__(), &Atom.to_string(elem(&1, 0)))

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
  @doc false
  # The value a script reads at a path, without metamethods.
  def value_at(state, path) do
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
      status: status,
      source: source(entry),
      compatibility: compatibility(name, entry)
    }
  end

  @doc false
  @spec signatures(String.t(), entry()) :: [signature()]
  def signatures(name, %{constant?: true}), do: [%{signature: name, params: []}]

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
