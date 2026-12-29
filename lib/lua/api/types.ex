defmodule Lua.API.Types do
  @moduledoc false
  # The `@lua` line above a `deflua`: read and checked when the module is
  # compiled, then used to check arguments, to describe them and to check results.

  import Lua.API, only: [is_table: 1, is_lua_func: 1, is_erl_func: 1]

  alias Lua.VM.ArgumentError, as: BadArgument

  @words [:string, :integer, :number, :boolean, :table, :function, :any]

  # The range of the floats which Lua takes for an integer, -2^63 up to 2^63.
  @min_integer -9_223_372_036_854_775_808.0
  @max_integer 9_223_372_036_854_775_808.0

  # --- Compile time ---

  # Takes the `@lua` waiting for the function head which follows, and returns
  # what it declares, or `nil` when there is none. An `@lua` which is not a list
  # or a map is somebody's own attribute, and is left alone.
  def capture(env, name, params) do
    case Module.get_attribute(env.module, :lua) do
      value when is_list(value) or (is_map(value) and not is_struct(value)) ->
        Module.delete_attribute(env.module, :lua)
        variadic? = Module.get_attribute(env.module, :variadic) == true
        declaration = declaration!(env, name, value, params, variadic?)
        ensure_once!(env, name, declaration)
        Module.put_attribute(env.module, :lua_api_type, {name, declaration})
        declaration

      _ ->
        nil
    end
  end

  # The declarations of a module by function name. Called before compiling, so an
  # `@lua` still waiting has no `deflua` below it.
  def declarations!(env) do
    case Module.get_attribute(env.module, :lua) do
      value when is_list(value) or (is_map(value) and not is_struct(value)) ->
        fail!(env, "@lua #{inspect(value)} has no deflua below it")

      _ ->
        env.module
        |> Module.get_attribute(:lua_api_type)
        |> Enum.reverse()
        |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    end
  end

  defp ensure_once!(env, name, %{min: min, max: max}) do
    for {^name, other} <- Module.get_attribute(env.module, :lua_api_type),
        other.min <= max and min <= other.max do
      fail!(env, "#{name} has two @lua lines for the same arguments. Keep one, above the first clause")
    end
  end

  defp declaration!(env, name, value, params, variadic?) do
    if not (Keyword.keyword?(value) and Keyword.keys(value) -- [:args, :returns] == []) do
      fail!(env, "@lua of #{name} takes :args and :returns, got: #{inspect(value)}")
    end

    args = Keyword.get(value, :args, [])

    if not Keyword.keyword?(args) do
      fail!(env, "@lua of #{name}: :args is a list of `name: type`, got: #{inspect(args)}")
    end

    declared = Enum.map(args, fn {arg, _} -> Atom.to_string(arg) end)

    if not same_names?(declared, params) do
      expected = Enum.map_join(params, ", ", &(&1.name || "_"))

      fail!(
        env,
        "@lua of #{name}: :args must name the arguments of the function in order, " <>
          "which are (#{expected}), got (#{Enum.join(declared, ", ")})"
      )
    end

    params =
      Enum.zip_with(params, args, fn param, {arg, spec} ->
        Map.merge(%{param | name: Atom.to_string(arg)}, spec!(env, name, spec))
      end)

    returns =
      case Keyword.fetch(value, :returns) do
        {:ok, returns} when is_list(returns) ->
          Enum.map(returns, &spec!(env, name, &1))

        {:ok, other} ->
          fail!(env, "@lua of #{name}: :returns is a list, one type for each result, got: #{inspect(other)}")

        :error ->
          nil
      end

    max = length(params)

    %{
      min: max - Enum.count(params, & &1.optional?),
      max: max,
      params: params,
      returns: returns,
      variadic?: variadic?
    }
  end

  defp same_names?(declared, params) do
    length(declared) == length(params) and
      declared |> Enum.zip(params) |> Enum.all?(fn {arg, param} -> param.name in [nil, arg] end)
  end

  # `type`, or `{type, doc: "..."}`.
  defp spec!(env, name, {tag, _} = type) when tag in [:list, :enum, :optional],
    do: %{type: type!(env, name, type), doc: nil}

  defp spec!(env, name, {type, [doc: doc]}) when is_binary(doc), do: %{type: type!(env, name, type), doc: doc}
  defp spec!(env, name, type), do: %{type: type!(env, name, type), doc: nil}

  defp type!(_env, _name, word) when word in @words, do: word
  defp type!(env, name, {:list, item}), do: {:list, type!(env, name, item)}
  defp type!(env, name, {:optional, type}), do: {:optional, type!(env, name, type)}

  defp type!(env, name, {:enum, [_ | _] = words} = type) do
    if Enum.all?(words, &is_binary/1), do: type, else: unknown!(env, name, type)
  end

  defp type!(env, name, %{} = fields) when not is_struct(fields) do
    Map.new(fields, fn
      {key, type} when is_atom(key) or is_binary(key) -> {key, type!(env, name, type)}
      _ -> unknown!(env, name, fields)
    end)
  end

  defp type!(env, name, other), do: unknown!(env, name, other)

  @spec unknown!(Macro.Env.t(), atom(), term()) :: no_return()
  defp unknown!(env, name, type) do
    fail!(
      env,
      "@lua of #{name}: unknown type #{inspect(type)}. A type is one of " <>
        "#{Enum.map_join(@words, ", ", &inspect/1)}, {:list, type}, {:optional, type}, " <>
        "{:enum, [strings]} or a map of field names to types"
    )
  end

  @spec fail!(Macro.Env.t(), String.t()) :: no_return()
  defp fail!(env, description), do: raise(CompileError, file: env.file, line: env.line, description: description)

  # --- Call time ---

  # The arguments a script passed, as the function is to get them. `arities` are
  # those of the function as a script counts them, so without the state.
  def check_arguments!(args, [%{variadic?: true, params: [param]} | _], _arities, function) do
    args
    |> Enum.with_index(1)
    |> Enum.map(fn {value, position} -> check!(param, value, position, function) end)
  end

  def check_arguments!(args, declarations, arities, function) do
    case match(declarations, args, arities) do
      {declaration, args, count} ->
        walk(taken(declaration, count), args, 1, function)

      # Too few for the only declaration, and for every clause: say which is
      # missing. Anything else is left to the check of the number of arguments.
      nil ->
        case declarations do
          [declaration] ->
            if length(args) in arities,
              do: args,
              else: walk(taken(declaration, length(args)), args, 1, function)

          _ ->
            args
        end
    end
  end

  # The signature of `Lua.docs/1` which a call with `args` is a call of, or `nil`
  # when none takes so many.
  def signature_for([signature], _args), do: signature

  def signature_for(signatures, args) do
    Enum.find(signatures, &Map.has_key?(&1, :varargs)) ||
      case signatures |> Enum.map(&bounds/1) |> match(args, []) do
        {%{signature: signature}, _args, _count} -> signature
        nil -> nil
      end
  end

  defp bounds(%{params: params} = signature),
    do: %{min: Enum.count(params, &(not &1.optional?)), max: length(params), params: params, signature: signature}

  # The declaration a call is for: one which takes so many arguments, or else one
  # whose arguments left out at the end all take `nil`.
  defp match(declarations, args, arities), do: select(declarations, args) || omitted(declarations, args, arities)

  defp select(declarations, args) do
    Enum.find_value(declarations, fn %{min: min, max: max} = declaration ->
      {args, count} = drop_nils(args, length(args), declaration)
      if count >= min and count <= max, do: {declaration, args, count}
    end)
  end

  defp omitted(declarations, args, arities) do
    count = length(args)

    if count not in arities do
      Enum.find_value(declarations, fn declaration ->
        missing = declaration |> taken(count) |> Enum.drop(count)

        if missing != [] and Enum.all?(missing, &match?(%{type: {:optional, _}}, &1)),
          do: {declaration, args, count}
      end)
    end
  end

  # A trailing `nil` for an argument with a default means the same as leaving it
  # out, as it does in Lua, unless the declared type takes `nil`.
  defp drop_nils(args, count, %{min: min, max: max} = declaration) do
    with true <- count > min and count <= max and List.last(args) == nil,
         %{optional?: true, type: type} when not (is_tuple(type) and elem(type, 0) == :optional) <-
           declaration |> taken(count) |> List.last() do
      drop_nils(Enum.drop(args, -1), count - 1, declaration)
    else
      _ -> {args, count}
    end
  end

  # The arguments which `count` values fill: all without a default, and as many
  # of the others, from the left, as there are values left.
  defp taken(%{params: params, min: min}, count), do: fill(params, count - min)

  defp fill([], _spare), do: []
  defp fill([%{optional?: false} = param | rest], spare), do: [param | fill(rest, spare)]
  defp fill([param | rest], spare) when spare > 0, do: [param | fill(rest, spare - 1)]
  defp fill([_param | rest], spare), do: fill(rest, spare)

  defp walk([], rest, _position, _function), do: rest

  defp walk([param | params], [value | values], position, function),
    do: [check!(param, value, position, function) | walk(params, values, position + 1, function)]

  defp walk([param | params], [], position, function),
    do: [check!(param, nil, position, function) | walk(params, [], position + 1, function)]

  defp check!(%{type: type, name: name}, value, position, function) do
    case cast(type, value) do
      {:ok, value} ->
        value

      :error ->
        raise BadArgument,
          function_name: function,
          arg_num: position,
          details: "#{name}: #{expected(type)} expected, got #{got(value)}"
    end
  end

  # Only the top level is looked at: what a table holds is described, not checked.
  defp cast({:optional, _type}, nil), do: {:ok, nil}
  defp cast({:optional, type}, value), do: cast(type, value)
  defp cast(:any, value) when value != nil, do: {:ok, value}
  defp cast(:string, value) when is_binary(value), do: {:ok, value}
  defp cast(:boolean, value) when is_boolean(value), do: {:ok, value}
  defp cast(:number, value) when is_number(value) or value in [:inf, :neg_inf, :nan], do: {:ok, value}
  defp cast(:integer, value) when is_integer(value), do: {:ok, value}

  defp cast(:integer, value)
       when is_float(value) and value >= @min_integer and value < @max_integer and trunc(value) == value,
       do: {:ok, trunc(value)}

  defp cast(:function, value) when is_lua_func(value) or is_erl_func(value), do: {:ok, value}
  defp cast(:table, value) when is_table(value), do: {:ok, value}
  defp cast({:list, _}, value) when is_table(value), do: {:ok, value}
  defp cast(%{}, value) when is_table(value), do: {:ok, value}
  defp cast({:enum, words}, value) when is_binary(value), do: if(value in words, do: {:ok, value}, else: :error)
  defp cast(_type, _value), do: :error

  defp expected({:optional, type}), do: expected(type) <> " or nil"
  defp expected({:list, _}), do: "table"
  defp expected(%{}), do: "table"
  defp expected(type), do: format(type)

  # How much of a string an error quotes.
  @quoted_bytes 32

  defp got(nil), do: "nil"
  defp got(value) when is_boolean(value) or is_number(value), do: to_string(value)

  defp got(value) when is_binary(value) do
    {shown, rest} =
      if byte_size(value) > @quoted_bytes,
        do: {binary_part(value, 0, @quoted_bytes), "..."},
        else: {value, ""}

    # A cut may split a character, and a Lua string need not be text at all.
    if String.valid?(shown), do: inspect(shown) <> rest, else: "a string"
  end

  defp got(value) when is_table(value), do: "table"
  defp got(value) when is_lua_func(value) or is_erl_func(value), do: "function"
  defp got(value) when value in [:inf, :neg_inf, :nan], do: "number"
  defp got(_value), do: "userdata"

  # --- Describing ---

  # A type as an editor for Lua writes it.
  def format(word) when word in @words, do: Atom.to_string(word)
  def format({:list, {tag, _} = item}) when tag in [:enum, :optional], do: "(#{format(item)})[]"
  def format({:list, item}), do: format(item) <> "[]"
  def format({:optional, {:enum, _} = type}), do: "(#{format(type)})?"
  def format({:optional, type}), do: format(type) <> "?"
  def format({:enum, words}), do: Enum.map_join(words, "|", &inspect/1)

  def format(%{} = fields) do
    inner =
      fields
      |> Enum.sort_by(&to_string(elem(&1, 0)))
      |> Enum.map_join(", ", fn {key, type} -> "#{key}: #{format(type)}" end)

    "{" <> inner <> "}"
  end

  # --- Checking results ---

  # Whether decoded results are what was declared, all the way down.
  def check_results(returns, results, lua) do
    declared = length(returns)
    got = length(results)

    if got > declared do
      {:error, "#{declared} results declared, got #{got}"}
    else
      returns
      |> Enum.with_index(1)
      |> Enum.reduce_while(:ok, fn {%{type: type}, position}, :ok ->
        case conform(type, Enum.at(results, position - 1), "result ##{position}", lua) do
          :ok -> {:cont, :ok}
          error -> {:halt, error}
        end
      end)
    end
  end

  defp conform({:optional, _}, nil, _at, _lua), do: :ok
  defp conform({:optional, type}, value, at, lua), do: conform(type, value, at, lua)

  # Decoding leaves a reference where a table contains itself. A type is finitely
  # deep, so following it ends.
  defp conform({:list, _} = type, {:tref, _} = ref, at, lua), do: conform(type, Lua.decode!(lua, ref), at, lua)
  defp conform(%{} = type, {:tref, _} = ref, at, lua), do: conform(type, Lua.decode!(lua, ref), at, lua)

  defp conform({:list, item}, value, at, lua) when is_list(value) do
    value = Enum.sort(value)

    if Enum.map(value, &elem(&1, 0)) == Enum.to_list(1..length(value)//1) do
      each(value, fn {index, element} -> conform(item, element, "#{at}[#{index}]", lua) end)
    else
      {:error, "#{at}: #{format({:list, item})} expected, got a table which is not a list"}
    end
  end

  defp conform(%{} = fields, value, at, lua) when is_list(value) do
    values = Map.new(value)
    each(fields, fn {key, type} -> conform(type, Map.get(values, to_string(key)), "#{at}.#{key}", lua) end)
  end

  defp conform(:table, value, _at, _lua) when is_list(value), do: :ok

  defp conform(type, value, at, _lua) do
    case cast(type, value) do
      {:ok, _} -> :ok
      :error -> {:error, "#{at}: #{expected(type)} expected, got #{got_decoded(value)}"}
    end
  end

  defp got_decoded(value) when is_list(value), do: "table"
  defp got_decoded(value) when is_function(value), do: "function"
  defp got_decoded(value), do: got(value)

  defp each(enumerable, check) do
    Enum.reduce_while(enumerable, :ok, fn element, :ok ->
      case check.(element) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  # --- Tool schemas ---

  # A JSON Schema of the arguments, or `nil` when one of them cannot be given as
  # JSON: a function which the tool cannot work without.
  def input_schema(params, nil) do
    if Enum.any?(params, &(required?(&1) and takes_function?(&1.type))) do
      nil
    else
      params = Enum.reject(params, &takes_function?(&1.type))

      %{
        type: "object",
        properties: Map.new(params, &{&1.name, property(&1)}),
        required: for(param <- params, required?(param), do: param.name)
      }
    end
  end

  def input_schema(_params, %{type: type, name: name} = varargs) do
    if not takes_function?(type) do
      items = %{type: "array", items: json(type)}
      %{type: "object", properties: %{name => Map.merge(items, note(varargs))}, required: []}
    end
  end

  defp required?(%{optional?: false, type: type}), do: not match?({:optional, _}, type)
  defp required?(_param), do: false

  # Whether no value of the type can be written as JSON.
  defp takes_function?({:optional, type}), do: takes_function?(type)
  defp takes_function?({:list, item}), do: takes_function?(item)

  defp takes_function?(%{} = fields),
    do: Enum.any?(fields, fn {_key, type} -> not match?({:optional, _}, type) and takes_function?(type) end)

  defp takes_function?(type), do: type == :function

  defp property(param), do: Map.merge(json(param.type), note(param))

  defp note(%{doc: nil}), do: %{}
  defp note(%{doc: doc}), do: %{description: doc}

  defp json(:any), do: %{}
  defp json(:function), do: %{}
  defp json(:table), do: %{type: ["object", "array"]}
  defp json(word) when word in @words, do: %{type: Atom.to_string(word)}
  defp json({:list, item}), do: %{type: "array", items: json(item)}
  defp json({:optional, type}), do: json(type)
  defp json({:enum, words}), do: %{type: "string", enum: words}

  # A field which needs a function is optional here, and is left out.
  defp json(%{} = fields) do
    fields = Map.reject(fields, fn {_key, type} -> takes_function?(type) end)

    %{
      type: "object",
      properties: Map.new(fields, fn {key, type} -> {to_string(key), json(type)} end),
      required: Enum.sort(for({key, type} <- fields, not match?({:optional, _}, type), do: to_string(key)))
    }
  end
end
