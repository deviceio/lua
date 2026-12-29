defmodule Lua.API do
  @moduledoc """
  Defines the Behaviour for defining a Lua API

  To create a module that exports functions to the global scope

      defmodule MyAPI do
        use Lua.API

        # Can be called via `print("hi")` in lua
        deflua print(msg), do: IO.puts msg
      end

  Optionally, you can provide a scope

      defmodule SpecificAPI do
        use Lua.API, scope: "namespace.domain"

        # Can be called via `namespace.domain.foo(5)` in lua
        deflua foo(v), do: v
      end

  You can access Lua state

      defmodule State do
        use Lua.API

        deflua bar(name), state do
          # Pulls the value of `number` out of state
          val = Lua.get!(state, [:number])

          2 * val
        end
      end

  Regular functions are not exported

      defmodule SpecificAPI do
        use Lua.API

        # Won't be exposed
        def baz(v), do: v
      end

  ## Installing an API

  A `Lua.API` can provide an optional `install/3` callback, which
  can run arbitrary Lua code or change the `Lua` state in any way.

  An `install/3` callback takes a `t:Lua.t/0` and should either return a
  Lua script to be evaluated, a `t:Lua.Chunk.t/0`, or return a new `t:Lua.t/0`

      defmodule WithInstall do
        use Lua.API, scope: "install"

        @impl Lua.API
        def install(lua, _scope, _data) do
          Lua.set!(lua, [:foo], "bar")
        end
      end

  If you don't need to write Elixir, but want to execute some Lua
  to setup global variables, modify state, or expose some additional
  APIs, you can simply return a Lua chunk directly using the `c` modifier
  on `Lua.sigil_LUA/2`

      defmodule WithLua do
        use Lua.API, scope: "whoa"

        import Lua

        @impl Lua.API
        def install(_lua, _scope, _data) do
          ~LUA[print("Hello at install time!")]c
        end
      end

  ## Guards

  When doing `use Lua.API`, we also import the guards documented in this API.
  This can be useful for having different function heads that match on encoded
  values. E.g.

      deflua say_type(value) when is_table(value), do: "table"

  Keep in mind that if you want to work with values passed to `deflua` functions,
  they still need to be decoded first.

  ## Documentation

  The `@doc` of a `deflua` function and the names of its arguments are kept, so
  that the host can read them with `docs/2` and `Lua.docs/1`, and scripts with
  `Lua.API.Help` when the host loads it. Write `@doc` for whoever writes the
  Lua:

      @doc "Finds pages whose title contains `query`."
      deflua search(query, limit \\\\ 10), do: ...

  A function without `@doc` is listed with its signature. `@doc false` leaves
  one out, and `use Lua.API, docs: false` a whole module.

  ## Types of arguments and results

  An `@lua` line above a `deflua` declares what the function takes and returns:

      @doc "Finds pages whose title contains `query`."
      @lua args: [
             query: :string,
             limit: {:integer, doc: "How many pages at most."},
             sort: {:enum, ["title", "newest"]}
           ],
           returns: [{:list, %{title: :string, path: :string}}]
      deflua search(query, limit \\\\ 10, sort \\\\ "title"), do: ...

  The arguments of a call are then checked before the function runs, and the
  error names the function, the argument and both types:

      bad argument #2 to 'docs.search' (limit: integer expected, got "5")

  The same declaration is in `Lua.docs/1`, is shown by `Lua.API.Help`, and
  `Lua.Doc.tool_schema/1` makes the description of a tool for a language model
  from it. A function without `@lua` is not checked.

  | Type | A script may pass |
  | --- | --- |
  | `:string`, `:boolean` | a string, a boolean |
  | `:number` | an integer or a float |
  | `:integer` | an integer, or a float such as `5.0`, which arrives as `5` |
  | `:table`, `{:list, type}`, `%{title: :string}` | a table |
  | `{:enum, ["a", "b"]}` | one of these strings |
  | `:function` | a function |
  | `:any` | anything but `nil` |
  | `{:optional, type}` | the type, or `nil`, or nothing |

  Write `{type, doc: "..."}` to say more about an argument or a result.

  `:args` names every argument of the function, in order, without the state. It
  is written once for all clauses of the same arguments, above the first one.
  A `@variadic` function declares one type, which each argument must have.
  `:returns` is a list with one type for each result.

  Only the value itself is checked, not what a table holds: the items of a
  `{:list, type}` and the fields of a map are described, and your function
  checks what it reads. Results are not checked when a script calls the
  function: use `check_returns!/3` in a test.

  An argument with a default may be left out, or passed as `nil` when no later
  argument is given. A script which gives a later one must give it too, unless
  its type is `{:optional, type}`, and then the function receives `nil`, not the
  default.

  ## Return values

  A function may return any value `Lua.encode!/2` accepts, and it is encoded
  for you, so maps, lists, functions and structs which implement `Lua.Encoder`
  can be returned as they are:

      deflua config, do: %{name: "Ada", tags: ["admin"]}

  A list which you return is the list of the function's results, one Lua value
  each, the way `return a, b` is in Lua. Wrap a list to return it as one table:

      # two values: local a, b = pair()
      deflua pair, do: [%{id: 1}, %{id: 2}]

      # one table: local users = users()
      deflua users, do: [[%{id: 1}, %{id: 2}]]

  A function which takes the state returns `{values, lua}`, or only `values`
  when it changed nothing:

      deflua current_user(), state do
        {%{name: "Ada"}, Lua.set!(state, [:seen], true)}
      end

  Each call builds a new table from what you return. To hand a script the same
  table twice, encode it once with `Lua.encode!/2` and return the reference.

  A returned keyword list raises: encode it with `Lua.encode!/2` to say that it
  is a table. So does a value which cannot be encoded, such as a tuple or a
  struct without a `Lua.Encoder` implementation, and a map with such a term as
  a key.

  A table or function which is already a Lua value, such as an argument, can be
  returned on its own, as in `[table, "ok"]`. Inside a map or list it raises.

  Arguments are not converted. A table passed to your function arrives as a
  reference, which `Lua.decode!/2` turns into Elixir data:

      deflua total(items), state do
        state |> Lua.decode!(items) |> Enum.map(fn {_, n} -> n end) |> Enum.sum()
      end

  ## Errors

  Call `runtime_exception!/1` or return `{:error, reason}` to give `pcall` a
  readable error. Other exceptions reach `pcall` as `"error in host function"`.

  The `reason` is encoded like a returned value, so a map arrives as a table,
  an atom as a string, and a struct as its `Lua.Encoder` implementation says.
  A reason which cannot be encoded reaches `pcall` as
  `"error in host function"`. The host finds the reason as you returned it on
  `exception.original.value`.

  > #### Warning {: .warning}
  >
  > A script can read and print what you put in a `reason`. Do not put private
  > host values in it, such as a password in a string or a map. The message
  > given to `runtime_exception!/1` reaches the script the same way.
  """

  alias Lua.API.Types

  defmacro __using__(opts) do
    scope = opts |> Keyword.get(:scope, "") |> String.split(".", trim: true)
    docs = Keyword.get(opts, :docs, true)

    quote do
      @behaviour Lua.API

      import Lua.API,
        only: [
          runtime_exception!: 1,
          deflua: 2,
          deflua: 3,
          validate_func!: 3,
          is_table: 1,
          is_userdata: 1,
          is_lua_func: 1,
          is_erl_func: 1
        ]

      Module.register_attribute(__MODULE__, :lua_function, accumulate: true)
      Module.register_attribute(__MODULE__, :lua_api_head, accumulate: true)
      Module.register_attribute(__MODULE__, :lua_api_type, accumulate: true)
      @lua_api_docs unquote(docs)
      @before_compile Lua.API

      @impl Lua.API
      def scope do
        unquote(scope)
      end
    end
  end

  @type scope_def :: list(String.t())

  @callback scope :: scope_def()
  @callback install(Lua.t(), scope_def(), any()) :: Lua.t() | Lua.Chunk.t() | String.t()
  @optional_callbacks [install: 3]

  @doc """
  Reads the documentation of a `Lua.API` module, sorted by name.

  `:scope` names the functions as `Lua.load_api/3` with the same option would.
  A module with `docs: false`, and a module which is not a `Lua.API`, has none.

      iex> [get, search] = Lua.API.docs(Lua.API.Help)
      iex> Enum.map(get.signatures ++ search.signatures, & &1.signature)
      ["help.get(name)", "help.search([query])"]
      iex> [get, _search] = Lua.API.docs(Lua.API.Help, scope: ["manual"])
      iex> get.name
      "manual.get"

  Use `Lua.docs/1` for what is loaded in a Lua state.
  """
  @spec docs(module(), keyword()) :: [Lua.Doc.t()]
  def docs(module, opts \\ []) do
    opts = Keyword.validate!(opts, [:scope])
    module = Code.ensure_loaded!(module)

    case opts[:scope] || (function_exported?(module, :scope, 0) && module.scope()) do
      false -> []
      scope -> Lua.Doc.of_module(module, scope |> List.wrap() |> Enum.map(&to_string/1))
    end
  end

  @doc """
  Calls a function of a Lua state and raises unless its results are what its
  `@lua` line declares. It is for tests: results are not checked otherwise.

  Returns the results, decoded, and the state, as `Lua.call_function!/3` does.
  A list must be a table with the keys `1` to `n`, a map must have each field
  which is not `{:optional, type}` and may have others, and more results than
  declared are an error. The function needs its docs kept (not `docs: false`).

      iex> lua = Lua.new() |> Lua.load_api(Lua.API.Help)
      iex> Lua.API.check_returns!(lua, "help.search", [])
      ** (ArgumentError) help.search declares no :returns, or is not a documented function of this state

  With a module which declares `returns: [{:list, :string}]` for `titles.all`:

      {[titles], _lua} = Lua.API.check_returns!(lua, "titles.all", [])
  """
  @spec check_returns!(Lua.t(), String.t() | [String.t() | atom()], [term()]) :: {[term()], Lua.t()}
  def check_returns!(%Lua{} = lua, name, args) do
    # A string is a dotted name. A list is the keys themselves, one of which may
    # hold a dot.
    path = if is_binary(name), do: String.split(name, "."), else: Enum.map(name, &to_string/1)
    name = Enum.join(path, ".")

    signatures =
      case Enum.find(Lua.docs(lua), &(&1.name == name)) do
        %{signatures: signatures} -> signatures
        nil -> []
      end

    if not Enum.any?(signatures, &Map.has_key?(&1, :returns)) do
      raise ArgumentError, "#{name} declares no :returns, or is not a documented function of this state"
    end

    signature = Types.signature_for(signatures, args)
    {results, lua} = Lua.call_function!(lua, path, args)

    returns =
      signature[:returns] ||
        raise ArgumentError, "#{name} declares no :returns for a call with #{length(args)} arguments"

    results = Lua.decode_list!(lua, results)

    case Types.check_results(returns, results, lua) do
      :ok -> {results, lua}
      {:error, message} -> raise "#{name}: #{message}"
    end
  end

  @doc """
  Is the value a reference to a Lua table?
  """
  defguard is_table(value)
           when is_tuple(value) and tuple_size(value) == 2 and elem(value, 0) == :tref

  @doc """
  Is the value a reference to userdata?

  Userdata stores arbitrary Elixir terms that can be passed through Lua
  but not directly manipulated by Lua code.
  """
  defguard is_userdata(value)
           when is_tuple(value) and tuple_size(value) == 2 and elem(value, 0) == :udref

  @doc """
  Is the value a reference to a Lua function?

  > #### Internal tuple shape {: .warning}
  > The `:lua_closure` / `:compiled_closure` tags this guard checks are VM
  > internals and are **not** part of the stable API — they may change between
  > releases. Match with this guard; do not pattern-match the tag tuples
  > directly.
  """
  defguard is_lua_func(value)
           when is_tuple(value) and tuple_size(value) == 3 and
                  (elem(value, 0) == :lua_closure or elem(value, 0) == :compiled_closure)

  @doc """
  Is the value a reference to an Erlang / Elixir function?

  > #### Internal tuple shape {: .warning}
  > The `:native_func` tag this guard checks is a VM internal and is **not**
  > part of the stable API. Match with this guard; do not pattern-match the tag
  > tuple directly.
  """
  defguard is_erl_func(value)
           when is_tuple(value) and tuple_size(value) == 2 and elem(value, 0) == :native_func

  @doc """
  Raises a runtime exception inside an API function, displaying contextual
  information about where the exception was raised.
  """
  defmacro runtime_exception!(message) do
    quote do
      if !function_exported?(__MODULE__, :scope, 0) do
        raise "runtime_exception!/1 can only be called on modules implementing Lua.API"
      end

      {function, _arity} = __ENV__.function

      raise Lua.RuntimeException,
        scope: scope(),
        function: function,
        message: unquote(message)
    end
  end

  @doc """
  Defines a function that can be exposed in Lua through `Lua.load_api/3`

      deflua add_two(number) when is_number(number) do
        number + 2
      end

  ## Accessing state

  Sometimes, you may want to access or modify the Lua environment in a `deflua`. This
  can be done by using the following syntax

      deflua get_value(key), state do
        # Access the Lua environment
        Lua.get!(state, [key])
      end

  To modify and return new state, return a tuple

      deflua set_value(key, value), state do
        # Return nothing but modify the state
        {[], Lua.set!(state, [key], value)}
      end

  ## Using guards

  Since `deflua` uses non-conventional syntax to receive the current state, make sure
  you specify the `when` clause and guards first, e.g.

      deflua set_int(key, value) when is_integer(value), state do
        # Return nothing but modify the state
        {[], Lua.set!(state, [key])}
      end

  Specifying the `when` clause and guards last will result in a confusing error message.

  ## Return values

  What a `deflua` returns is encoded for Lua, as described in
  [Return values](#module-return-values). Arguments are not decoded: use
  `Lua.decode!/2` on the ones you need as Elixir data.

  ## Variadic functions

  Technically, all Lua functions are variadic, which means they can receive
  a variable number of arguments. As a convenience, `Lua` applies your arguments to
  `deflua` functions so that they can be written in idiomatic Elixir.

  If you need to handle variadic arguments, annotate the function with the `@variadic`
  module attribute.

      @variadic true
      deflua print(args) do
        IO.puts(Enum.join(args, " "))
      end

  > #### @variadic behavior {: .neutral}
  > When using the `@variadic` attribute, note that it is per-function. `Lua` will
  > reset this attribute after every function definition, so there is no need to
  > manually reset it yourself

  """
  defmacro deflua(fa, state, rest) do
    name =
      case fa do
        {:when, _, [{name, _, _} | _]} -> name
        {name, _, _} -> name
      end

    # Read before the state is added to the arguments: a script never passes it.
    params = params(fa)

    {fa, _acc} =
      Macro.prewalk(fa, :ok, fn
        {^name, context, args}, acc ->
          {{name, context, args ++ List.wrap(state)}, acc}

        ast, acc ->
          {ast, acc}
      end)

    quote do
      Lua.Doc.capture(
        __MODULE__,
        unquote(name),
        unquote(Macro.escape(params)),
        Lua.API.Types.capture(__ENV__, unquote(name), unquote(Macro.escape(params)))
      )

      @lua_function validate_func!(
                      {unquote(name), true, Module.delete_attribute(__MODULE__, :variadic) || false},
                      __MODULE__,
                      @lua_function
                    )
      def unquote(fa), unquote(rest)
    end
  end

  @doc """
  See `deflua/3`
  """
  defmacro deflua(fa, rest) do
    name =
      case fa do
        {:when, _, [{name, _, _} | _]} -> name
        {name, _, _} -> name
      end

    quote do
      Lua.Doc.capture(
        __MODULE__,
        unquote(name),
        unquote(Macro.escape(params(fa))),
        Lua.API.Types.capture(__ENV__, unquote(name), unquote(Macro.escape(params(fa))))
      )

      @lua_function validate_func!(
                      {unquote(name), false, Module.delete_attribute(__MODULE__, :variadic) || false},
                      __MODULE__,
                      @lua_function
                    )
      def unquote(fa), unquote(rest)
    end
  end

  # The arguments of a function head, each with the name it is written with, or
  # `nil` for a pattern which names none.
  defp params({:when, _, [head | _]}), do: params(head)

  defp params({_, _, args}) when is_list(args) do
    Enum.map(args, fn
      {:\\, _, [pattern, _default]} -> %{name: param_name(pattern), optional?: true}
      pattern -> %{name: param_name(pattern), optional?: false}
    end)
  end

  defp params(_no_parens), do: []

  defp param_name({:=, _, [left, right]}), do: param_name(left) || param_name(right)

  defp param_name({name, _, context}) when is_atom(name) and is_atom(context) do
    case name |> Atom.to_string() |> String.trim_leading("_") do
      "" -> nil
      name -> name
    end
  end

  defp param_name(_pattern), do: nil

  @doc false
  def install(lua, module, scope, data) do
    if function_exported?(module, :install, 3) do
      case module.install(lua, scope, data) do
        %Lua{} = lua ->
          lua

        code when is_binary(code) or is_struct(code, Lua.Chunk) ->
          {_, lua} = Lua.eval!(lua, code)
          lua

        other ->
          raise Lua.RuntimeException,
                "Lua.API.install/1 must return %Lua{}, %Lua.Chunk{}, or Lua literal, got #{inspect(other)}"
      end
    else
      lua
    end
  end

  defmacro __before_compile__(env) do
    attributes =
      env.module
      |> Module.get_attribute(:lua_function)
      |> Enum.uniq()
      |> Enum.reverse()

    docs =
      if Module.get_attribute(env.module, :lua_api_docs) do
        env.module |> Module.get_attribute(:lua_api_head) |> Enum.reverse() |> Lua.Doc.entries()
      else
        %{}
      end

    types = Types.declarations!(env)

    # Only a module which declares something has the function, so that loading
    # one which does not costs nothing.
    declared =
      if types != %{} do
        quote do
          @doc false
          def __lua_api_types__ do
            unquote(Macro.escape(types))
          end
        end
      end

    quote do
      unquote(declared)

      def __lua_functions__ do
        unquote(Macro.escape(attributes))
      end

      @doc false
      def __lua_api_docs__ do
        unquote(Macro.escape(docs))
      end
    end
  end

  @doc false
  def validate_func!({name, state, variadic}, module, values) do
    issue =
      Enum.find(values, fn
        {^name, new_state, _variadic} -> new_state != state
        _ -> false
      end)

    if issue do
      raise CompileError,
        description:
          "#{Exception.format_mfa(module, name, [])} is inconsistently using state. Please make all clauses consistent"
    end

    {name, state, variadic}
  end
end
