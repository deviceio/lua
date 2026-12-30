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

`Lua.docs/1` lists what a script can call, under the names it calls them by: the
functions you loaded, and the standard library. `source` tells them apart:
`:host` for yours, `:stdlib` for the library's, and `:script` for a Lua function
a script put under a library name:

```elixir
# read
lua = Lua.load_api(Lua.new(), PagesAPI)

own = Enum.filter(Lua.docs(lua), &(&1.source == :host))
signatures = for doc <- own, signature <- doc.signatures, do: signature.signature
#=> ["docs.count()", "docs.search(query [, limit])"]

search = Enum.find(Lua.docs(lua), &(&1.name == "docs.search"))
search.summary
#=> "Finds pages whose title contains `query`, at most `limit` of them."
search.examples
#=> ["for _, title in ipairs(docs.search(\"install\")) do print(title) end\n"]
```

Each is a `Lua.Doc`, with one of `signatures` for each arity of the function,
each with its own `params`. `Lua.API.docs/2` reads the same from a module,
without a Lua state.

The `summary` is the first paragraph of the `@doc` on one line. The `examples`
are its fenced blocks marked `lua`, with backticks or tildes. An indented block
is not taken for an example, so fence yours.

A list of the functions for a prompt or a help page is one line:

```elixir
# list
lua = Lua.load_api(Lua.new(), PagesAPI)

text =
  lua
  |> Lua.docs()
  |> Enum.filter(&(&1.source == :host))
  |> Enum.map_join("\n", fn doc ->
    "#{Enum.map_join(doc.signatures, " or ", & &1.signature)} -- #{doc.summary}"
  end)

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
  return found.signatures[1].signature, help.get(found.name).examples[1]
  """)

results
#=> ["docs.search(query [, limit])", "for _, title in ipairs(docs.search(\"install\")) do print(title) end\n"]
```

Tell whoever writes the scripts, a person or a model, that `help` is there:

> Call `help.search("word")` to find functions, then `help.get(name).doc` to
> read about one before you call it.

A script which can call `help` reads the whole `@doc` of every listed function
which is not blocked. Do not put there what a script must not see.

Both return `name`, `source`, `summary`, `status` and `signatures`, each of those with
`signature` and `params` (`name` and `optional`). `help.get` adds `doc`,
`examples`, `variadic` and `compatibility`. Of a blocked or removed function a
script gets only `name`, `source` and `status`, and `help.search` finds it by its
name alone.

`help` obeys the limits of the state. A call is charged to `:max_instructions`,
one instruction for each 16 bytes searched or returned and 16 for each function
listed, the standard library's included. A search looks at all of them, so it
costs a few thousand instructions whatever it finds, and `help.search()` with no
query about 6,000. `help.get(name)` costs what it returns, and two
instructions for each module you loaded. A doc, summary or example longer than
`:max_string_bytes`, or a list longer than `:max_table_elements`, raises an
error.

## The standard library

Every function and constant of the standard library has an entry, so a script
can ask before it calls:

```elixir
# stdlib
lua = Lua.load_api(Lua.new(), Lua.API.Help)

{results, _lua} =
  Lua.eval!(lua, ~S"""
  local format = help.get("string.format")
  local thread = help.get("coroutine.create")
  return format.signatures[1].signature, format.status, thread.status, help.get("string.rep").examples[1]
  """)

results
#=> ["string.format(formatstring, ...)", "available", "unavailable", "print(string.rep(\"ab\", 3, \",\")) --> ab,ab,ab\n"]
```

Each has one example in `examples`: a few lines which run as they are, with
what they print in `-->` comments. A function the sandbox closes has one for a
state that allows it. Of what the library does not have there is one only where
something else does the job, as `load` does for `dofile`.

`status` is what this state does with the name:

| Status | Meaning |
| --- | --- |
| `:available` | It can be called. |
| `:sandboxed` | The sandbox closed it. |
| `:removed` | The host or a script took the name away. |
| `:unavailable` | The library does not have it, or it needs a file system and none was given. |

`compatibility` says what to watch for, with only the keys that apply:
`:differs` (how it differs from PUC Lua 5.3), `:partial`, `:limits`,
`:filesystem`, and `default_sandbox: :blocked` when `Lua.new/1` closes it unless
told otherwise.

When something else is put under a built-in name, the entry loses the library's
text and `source` says what it can. An Elixir function you set is `:host`. A Lua
function, or another function of the library, is `:script`. A plain value, such
as a number put at `math.pi`, says nothing of who put it, so it stays `:stdlib`
and its `doc` says it was changed.

## Choose what is listed

* A function without `@doc` is listed with its signature and no text.
* `@doc false` leaves a function out. It can still be called: hiding a doc is
  not a way to protect a function.
* `use Lua.API, docs: false` keeps no docs for a module at all.
* A function blocked with `Lua.sandbox/2` has the status `:sandboxed`.
  `Lua.docs/1` still gives your application its text.

## How signatures are made

The argument names are those of the Elixir function. The `state` argument is not
shown, since a script never passes it.

| Elixir | Signature |
| --- | --- |
| `deflua search(query, limit \\ 10)` | `search(query [, limit])` |
| `deflua ping(_opts), state` | `ping(opts)` |
| `@variadic true` and `deflua count(args)` | `count(...)` |
| `deflua pair({:tref, _}, value)` | `pair(arg1, value)` |
| `deflua fetch(id)` and `deflua fetch(name, id)` | two signatures: `fetch(id)`, `fetch(name, id)` |

Several clauses of one function make one entry, with the text of the first one
which has a `@doc`.

## What is listed

The list is what a script can call of what `Lua.load_api/3` loaded. A function
which has since been replaced or removed, with `Lua.set!/3`, by the script or by
a later load, is left out.

A value set with `Lua.set!/3` is not listed, also when an `c:Lua.API.install/3`
callback sets it, and nor is the standard library. A function is looked for
where it was loaded: a copy which a script keeps under another name is not
listed. Loading the module again lists what it loads.

## Cost

The docs are part of your compiled module, so they are there in a release, also
one which strips the BEAM files of their documentation chunk. Loading a module
into a Lua state copies none of the text: a state keeps the module's name and
the functions it set.
