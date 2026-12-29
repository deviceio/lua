# Documenting your functions

The functions you give a script are only useful to whoever writes the script if
they can find out what those functions are. Write `@doc` on a `deflua` function,
as you would on any Elixir function, and you can read it back while your program
runs: to show on a page, to put in the description of a tool given to a language
model, or to let the script itself look it up.

## Write the doc for the person writing Lua

```elixir
# api
defmodule PagesAPI do
  use Lua.API, scope: "docs"

  @doc """
  Finds pages whose title contains `query`, at most `limit` of them.

  ```lua
  for _, title in ipairs(docs.search("install")) do print(title) end
  ```
  """
  deflua search(query, limit \\ 10) do
    titles = ["Install", "Upgrade"]
    query = String.downcase(query)

    [titles |> Enum.filter(&String.contains?(String.downcase(&1), query)) |> Enum.take(limit)]
  end

  @doc "Counts the pages."
  deflua count(), do: 2
end
```

## Read it from your application

`Lua.docs/1` lists the functions loaded into a Lua state, under the names a
script calls them by:

```elixir
# read
lua = Lua.load_api(Lua.new(), PagesAPI)

signatures = Enum.map(Lua.docs(lua), & &1.signature)
#=> ["docs.count()", "docs.search(query [, limit])"]

search = Enum.find(Lua.docs(lua), &(&1.name == "docs.search"))
search.summary
#=> "Finds pages whose title contains `query`, at most `limit` of them."
search.examples
#=> ["for _, title in ipairs(docs.search(\"install\")) do print(title) end\n"]
```

Each is a `Lua.Doc`. `Lua.API.docs/2` reads the same from a module, without a
Lua state.

A list of the functions for a prompt or a help page is one line:

```elixir
# list
lua = Lua.load_api(Lua.new(), PagesAPI)

text = Enum.map_join(Lua.docs(lua), "\n", &"#{&1.signature} -- #{&1.summary}")
#=> "docs.count() -- Counts the pages.\ndocs.search(query [, limit]) -- Finds pages whose ..."
```

## Let scripts look it up

`Lua.API.Help` gives scripts `help.search(query)` and `help.get(name)`. It is
off until you load it:

```elixir
# help
lua = Lua.new() |> Lua.load_api(PagesAPI) |> Lua.load_api(Lua.API.Help)

{results, _lua} =
  Lua.eval!(lua, ~S"""
  local found = help.search("title")[1]
  return found.signature, help.get(found.name).examples[1]
  """)

results
#=> ["docs.search(query [, limit])", "for _, title in ipairs(docs.search(\"install\")) do print(title) end\n"]
```

Tell whoever writes the scripts, a person or a model, that `help` is there:

> Call `help.search("word")` to find functions, then `help.get(name).doc` to
> read about one before you call it.

A script which can call `help` reads the whole `@doc` of every listed function.
Do not put there what a script must not see.

## Choose what is listed

* A function without `@doc` is listed with its signature and no text.
* `@doc false` leaves a function out. It can still be called: hiding a doc is
  not a way to protect a function.
* `use Lua.API, docs: false` keeps no docs for a module at all.
* A function blocked with `Lua.sandbox/2` has the status `:sandboxed`.

## How signatures are made

The argument names are those of the Elixir function. The `state` argument is not
shown, since a script never passes it.

| Elixir | Signature |
| --- | --- |
| `deflua search(query, limit \\ 10)` | `search(query [, limit])` |
| `deflua ping(_opts), state` | `ping(opts)` |
| `@variadic true` and `deflua count(args)` | `count(...)` |
| `deflua pair({:tref, _}, value)` | `pair(arg1, value)` |
| `deflua fetch(id)` and `deflua fetch(name, id)` | `fetch(id)` and `fetch(name, id)` |

Several clauses of one function make one entry, with the text of the first one
which has a `@doc`.

## What is not listed

Only `deflua` functions loaded with `Lua.load_api/3` are listed. A value set with
`Lua.set!/3` is not, also when an `c:Lua.API.install/3` callback sets it, and nor
is the standard library. The list is what your application loaded: a script which
assigns over a function does not change it.

## Cost

The docs are part of your compiled module, so they are there in a release, also
one which strips the BEAM files of their documentation chunk. Loading a module
into a Lua state copies none of the text: a state keeps only the module's name.
