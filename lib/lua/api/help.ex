defmodule Lua.API.Help do
  @moduledoc """
  Lets scripts read the documentation of the Elixir functions loaded into their
  Lua state.

  It is not loaded unless you load it:

      iex> lua = Lua.load_api(Lua.new(), Lua.API.Help)
      iex> {[signature], _lua} = Lua.eval!(lua, ~S|return help.get("help.get").signatures[1].signature|)
      iex> signature
      "help.get(name)"

  A script can then find a function and read about it:

  ```lua
  for _, f in ipairs(help.search("page")) do print(f.name, f.summary) end
  print(help.get("docs.search").doc)
  ```

  > #### It shows every doc {: .warning}
  >
  > A script which can call `help` reads the whole `@doc` of every function
  > loaded with `Lua.load_api/3` which is not hidden and not blocked. Load it
  > only when what you wrote there is meant for whoever writes the scripts.

  `help` tells of what the script can call. A function which has since been
  replaced or removed is not there. Of one blocked with `Lua.sandbox/2` it gives
  the `name` and the `status`, and nothing of its doc.

  ## Limits

  A call is charged to `:max_instructions`, one instruction for each 16 bytes
  searched or returned and 16 for each loaded function. A result obeys
  `:max_string_bytes` and `:max_table_elements`: a doc longer than the one, or
  more matches than the other, raises an error.

  Pass `:scope` to `Lua.load_api/3` to give it another name than `help`.
  """

  use Lua.API, scope: "help"

  alias Lua.VM.Limits
  alias Lua.VM.RuntimeError

  # A query is compared with every doc, so its size is bounded.
  @max_query_bytes 200

  # What looking at one function, or returning one, costs before any of its text:
  # 16 instructions.
  @function_units 256

  @doc """
  Lists the functions whose signature or documentation contains `query`, or all
  of them. The search ignores the case of ASCII letters and takes `query` as
  plain text, not as a Lua pattern. It holds at most #{@max_query_bytes} bytes.

  Each result has a `name`, a `summary`, a `status` and `signatures`, one for
  each arity, each with a `signature` and `params`, and with the types of the
  arguments and results where they are declared. The `status` is
  `"sandboxed"` for a blocked function, which is found by its name alone and has
  only `name` and `status`, and `"available"` otherwise.

  ```lua
  for _, f in ipairs(help.search("help")) do print(f.name, f.summary) end
  ```
  """
  deflua search(query \\ nil), state do
    if not query?(query) do
      runtime_exception!("query must be a string of at most #{@max_query_bytes} bytes")
    end

    needle = String.downcase(query || "", :ascii)

    # Each step is paid for before it is taken.
    state = charge(state, Lua.Doc.count(state.state) * @function_units)
    listed = Lua.Doc.listed(state.state)

    state = charge(state, if(needle == "", do: 0, else: sum(listed, &searched_bytes/1)))
    found = Enum.filter(listed, &matches?(&1, needle))
    check_elements!(state, found)

    state = charge(state, sum(found, &(@function_units + found_bytes(&1))))
    {[Enum.map(found, &result(state, &1))], state}
  end

  @doc """
  Reads about one function, by its name such as `"help.search"`. Returns `nil`
  when there is no function of that name.

  Beside what `help.search` returns there is `doc`, the list of `examples` and
  `variadic`. Of a blocked function there is only `name` and `status`.

  ```lua
  print(help.get("help.search").doc)
  ```
  """
  deflua get(name), state do
    if is_binary(name) do
      state = charge(state, @function_units + byte_size(name))

      case Lua.Doc.lookup(state.state, name) do
        nil ->
          {[nil], state}

        {_, _, :sandboxed} = found ->
          state = charge(state, byte_size(name))
          {[result(state, found)], state}

        {_, entry, _} = found ->
          state = charge(state, found_bytes(found) + size(entry.doc) + sum(entry.examples, &byte_size/1))
          check_elements!(state, entry.examples)
          Enum.each([entry.doc | entry.examples], &check_string!(state, &1))

          full =
            Map.merge(result(state, found), %{doc: entry.doc, examples: entry.examples, variadic: entry.variadic?})

          {[full], state}
      end
    else
      {[nil], state}
    end
  end

  defp query?(nil), do: true
  defp query?(query), do: is_binary(query) and byte_size(query) <= @max_query_bytes

  defp matches?(_found, ""), do: true
  defp matches?({name, _entry, :sandboxed}, needle), do: contains?(name, needle)

  defp matches?({name, entry, :available}, needle) do
    String.contains?(entry.search, needle) or
      Enum.any?(Lua.Doc.signatures(name, entry), &contains?(&1.signature, needle))
  end

  defp contains?(text, needle), do: text |> String.downcase(:ascii) |> String.contains?(needle)

  # What a search of one function reads, and what a result holds beside the doc.
  defp searched_bytes({name, _entry, :sandboxed}), do: byte_size(name)
  defp searched_bytes({name, entry, _}), do: signature_bytes(name, entry) + byte_size(entry.search)

  defp found_bytes({name, _entry, :sandboxed}), do: byte_size(name)
  defp found_bytes({name, entry, _}), do: byte_size(name) + signature_bytes(name, entry) + size(entry.summary)

  defp signature_bytes(name, entry),
    do: sum(entry.arities, &(byte_size(name) + byte_size(&1.arguments) + 2 + declared_bytes(&1)))

  defp declared_bytes(%{help: %{bytes: bytes}}), do: bytes
  defp declared_bytes(_arity), do: 0

  defp size(nil), do: 0
  defp size(text), do: byte_size(text)

  defp sum(list, bytes), do: Enum.reduce(list, 0, &(bytes.(&1) + &2))

  defp result(state, {name, _entry, :sandboxed}) do
    check_string!(state, name)
    %{name: name, status: :sandboxed}
  end

  defp result(state, {name, entry, status}) do
    signatures =
      Enum.zip_with(entry.arities, Lua.Doc.signatures(name, entry), fn arity, %{signature: signature, params: params} ->
        check_string!(state, signature)
        check_elements!(state, params)

        case arity do
          %{help: %{fields: fields, longest: longest}} ->
            Limits.check_string_size!(longest, state.state.max_string_bytes, state.state)
            check_elements!(state, Map.get(fields, :returns, []))
            Map.put(fields, :signature, signature)

          _ ->
            %{signature: signature, params: Enum.map(params, &%{name: &1.name, optional: &1.optional?})}
        end
      end)

    check_elements!(state, signatures)
    check_string!(state, entry.summary)

    %{name: name, signatures: signatures, summary: entry.summary, status: status}
  end

  defp charge(lua, units), do: %{lua | state: Limits.charge!(lua.state, units)}

  # Both carry the state, so that a script which catches the error has still paid.
  defp check_string!(_lua, nil), do: :ok

  defp check_string!(%{state: state}, text), do: Limits.check_string_size!(byte_size(text), state.max_string_bytes, state)

  defp check_elements!(%{state: state}, list) do
    if length(list) > state.cold.max_table_elements do
      raise RuntimeError, value: "too many results", state: state
    end
  end
end
