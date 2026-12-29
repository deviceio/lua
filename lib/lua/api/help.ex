defmodule Lua.API.Help do
  @moduledoc """
  Lets scripts read the documentation of the Elixir functions loaded into their
  Lua state.

  It is not loaded unless you load it:

      iex> lua = Lua.load_api(Lua.new(), Lua.API.Help)
      iex> {[signature], _lua} = Lua.eval!(lua, ~S[return help.get("help.get").signature])
      iex> signature
      "help.get(name)"

  A script can then find a function and read about it:

  ```lua
  for _, f in ipairs(help.search("page")) do print(f.signature, f.summary) end
  print(help.get("docs.search").doc)
  ```

  > #### It shows every doc {: .warning}
  >
  > A script which can call `help` reads the whole `@doc` of every function
  > loaded with `Lua.load_api/3` which is not hidden. Load it only when what you
  > wrote there is meant for whoever writes the scripts.

  Pass `:scope` to `Lua.load_api/3` to give it another name than `help`.
  """

  use Lua.API, scope: "help"

  # A query is compared with every doc, so its size is bounded.
  @max_query_bytes 200

  @doc """
  Lists the functions whose signature or documentation contains `query`, or all
  of them. The search ignores the case of ASCII letters and takes `query` as
  plain text, not as a Lua pattern. It holds at most #{@max_query_bytes} bytes.

  Each result has a `name`, `signature`, `summary` and `status`, which is
  `"sandboxed"` for a blocked function and `"available"` otherwise.

  ```lua
  for _, f in ipairs(help.search("help")) do print(f.signature, f.summary) end
  ```
  """
  deflua search(query \\ nil), state do
    if not query?(query) do
      runtime_exception!("query must be a string of at most #{@max_query_bytes} bytes")
    end

    needle = String.downcase(query || "", :ascii)

    results =
      for doc <- Lua.docs(state), matches?(doc, needle) do
        %{name: doc.name, signature: doc.signature, summary: doc.summary, status: doc.status}
      end

    {[results], state}
  end

  @doc """
  Reads about one function, by its name such as `"help.search"`. Returns `nil`
  when there is no function of that name.

  Beside what `help.search` returns there is `doc`, the list of `examples`,
  `params`, each with a `name` and `optional`, and `variadic`.

  ```lua
  print(help.get("help.search").doc)
  ```
  """
  deflua get(name), state do
    found =
      Enum.find_value(Lua.docs(state), fn doc ->
        doc.name == name &&
          %{
            name: doc.name,
            signature: doc.signature,
            summary: doc.summary,
            status: doc.status,
            doc: doc.doc,
            examples: doc.examples,
            params: Enum.map(doc.params, &%{name: &1.name, optional: &1.optional?}),
            variadic: doc.variadic?
          }
      end)

    {[found || nil], state}
  end

  defp query?(nil), do: true
  defp query?(query), do: is_binary(query) and byte_size(query) <= @max_query_bytes

  defp matches?(_doc, ""), do: true

  defp matches?(doc, needle) do
    Enum.any?([doc.signature, doc.doc || ""], &(&1 |> String.downcase(:ascii) |> String.contains?(needle)))
  end
end
