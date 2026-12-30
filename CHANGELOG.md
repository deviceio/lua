# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

**Upgrading?** From 1.1, see [Upgrading to 1.2](guides/upgrading-to-1.2.md).
From a Luerl-based 0.x release, see [Migrating to 1.0](guides/migrating-to-1.0.md).

## [Unreleased]

<!-- FINAL PASS: set the release date. -->
## [1.3.0] - TBD

Scripts can now work with files without touching your disk. You hand a sandboxed script a file system
that lives inside its Lua state, it uses Lua's normal `io` library, and you read back what it wrote. This
release also adds docs that you and your scripts can read while the program runs, for the standard library
and for the functions you add, and `Lua.eval/3`, which returns errors instead of raising them.

If you set no file system, scripts can reach exactly what they could before. A few fixes can still change
what your scripts or host code see: read [Breaking changes](#breaking-changes) before you upgrade.

### Highlights

#### Files for sandboxed scripts

Give a script some input, let it write a result, and take the result out. Nothing it does reaches your
disk. ([#616](https://github.com/deviceio/lua/pull/616), [#632](https://github.com/deviceio/lua/pull/632))

```elixir
lua = Lua.new(sandbox: Lua.Sandbox.files(%{"/in/prices.csv" => "apple,3\npear,5\n"}))

{_, lua} =
  Lua.eval!(lua, ~S"""
  local total = 0
  for line in io.lines("/in/prices.csv") do
    total = total + tonumber(line:match(",(%d+)$"))
  end
  local out = io.open("/out/total.txt", "w")
  out:write(total, "\n")
  out:close()
  """)

{:ok, total, _fs} = VFS.read_file(Lua.files(lua), "/out/total.txt")
total
# "8\n"
```

Scripts also get `os.remove`, `os.rename`, `os.tmpname`, and `lfs` for directories. How much they can
write is limited by default, and a function you block, such as `io.open`, stays blocked.

To keep the files somewhere else, such as a database, write your own file system for the
[`vfs`](https://hexdocs.pm/vfs) package. What a script wrote is saved however it ends, also with an error or
when it runs out of budget. ([#643](https://github.com/deviceio/lua/pull/643))

Read more: [Giving scripts files](guides/files.md) and [the limits, in `Lua.Sandbox.files/1`](`Lua.Sandbox.files/1`).

#### Docs for everything a script can call

`Lua.docs/1` lists what a script can call, with signatures and text: all of the standard library, and your
own `deflua` functions with the `@doc` you wrote on them. It works in a release too. Show it on a help
page, or put it in the prompt of a model that writes the scripts.
([#604](https://github.com/deviceio/lua/pull/604), [#617](https://github.com/deviceio/lua/pull/617), [#639](https://github.com/deviceio/lua/pull/639))

```elixir
defmodule Pages do
  use Lua.API, scope: "docs"

  @doc "Finds pages whose title contains `query`."
  deflua search(query, limit \\ 10), do: Enum.take(["Install: #{query}"], limit)
end

lua = Lua.load_api(Lua.new(), Pages)

for doc <- Lua.docs(lua), doc.source == :host, do: {hd(doc.signatures).signature, doc.summary}
# [{"docs.search(query [, limit])", "Finds pages whose title contains `query`."}]
```

Load `Lua.API.Help` as well, and scripts can look functions up themselves. Every standard library function
that a script can call comes with a short example that runs as it is:

```elixir
lua = Lua.load_api(Lua.new(), Lua.API.Help)

{[example, status], _lua} =
  Lua.eval!(lua, ~S|return help.get("string.rep").examples[1], help.get("os.getenv").status|)

{example, status}
# {"print(string.rep(\"ab\", 3, \",\")) --> ab,ab,ab\n", "sandboxed"}
```

Each entry also says whether this state allows the function, and where it differs from Lua 5.3.

Read more: [Documenting your functions](guides/function-docs.md), which also covers the standard library,
[`Lua.Doc`](`Lua.Doc`) and [`Lua.API.Help`](`Lua.API.Help`).

#### Errors without raising

When a script raises a table, you need the state it left behind to read that table. `Lua.eval!/3` cannot
give you that state, and `Lua.eval/3` does. ([#601](https://github.com/deviceio/lua/pull/601))

```elixir
{:error, exception, lua} = Lua.eval(Lua.new(), ~S|error({code = "forbidden"})|)

Lua.decode!(lua, exception.value)
# [{"code", "forbidden"}]
```

Read more: [`Lua.eval/3`](`Lua.eval/3`).

### Performance

Most scripts run at the same speed as on 1.2.0. A script that writes out a long table is much faster, because
the time no longer grows with the square of the length: a table of 8,000 numbers goes from 14 to 0.5 ms, and
one of 8,000 small tables from about 150 to 4 ms. ([#603](https://github.com/deviceio/lua/pull/603))

### Breaking changes

We judge these to be fixes, but code that relied on the old behavior can notice them.

**Errors that pass through your Elixir functions**

- When a script calls your function, and your function calls back into Lua and lets an error through, the
  script's `pcall` now gets the value that was raised. It used to get a string that starts with
  `Lua runtime error:`. A script that joins the error to a string or calls string methods on it should use
  `tostring(err)` first. ([#602](https://github.com/deviceio/lua/pull/602))
- If your function raises an exception that holds a Lua table or function, as in `raise e.original`, `pcall`
  gets a string that says so in place of the value. Return `{:error, value}` for a value the script passed in,
  or `{:error, value, lua}` for one that came with a newer state. ([#602](https://github.com/deviceio/lua/pull/602), [#641](https://github.com/deviceio/lua/pull/641))

**Table constructors**

- `{ ... }` evaluates and stores its fields in the order written, as Lua 5.3 does. This changes only
  constructors that mix plain values with named or keyed fields, or compute their keys:
  `({[1] = "a", "b"})[1]` is now `"b"`, and in `{f(), done = true}` the call gives one value. Compile
  saved chunks again to get this. ([#615](https://github.com/deviceio/lua/pull/615))
- A constructor that stores 50 or more plain values, counting what a call or `...` at its end returns,
  uses more of `:max_instructions`: about one instruction for every 16 values. Raise the limit if a script
  runs close to it. ([#603](https://github.com/deviceio/lua/pull/603))

**Host code**

- A module that does `import Lua` and calls a function of its own, or from another import, named `eval/2`,
  `eval/3`, `docs/1`, `files/1`, `put_files/2` or `file_error/1` no longer compiles. Import only what you
  use, such as `import Lua, only: [sigil_LUA: 2]`. ([#601](https://github.com/deviceio/lua/pull/601), [#604](https://github.com/deviceio/lua/pull/604), [#616](https://github.com/deviceio/lua/pull/616))

### Changed

<!-- FINAL PASS: the vfs version below, after the move to vfs 0.2.0. -->
- The library now depends on [`vfs`](https://hex.pm/packages/vfs), and needs `telemetry` 1.3 or later (it was 1.1). If your
  application calls `VFS` itself, also add `{:vfs, "~> 0.1.0"}` to your own dependencies. ([#616](https://github.com/deviceio/lua/pull/616))
- A sandbox now remembers which file functions you blocked or removed by name, so
  `Lua.Sandbox.block(:io)` no longer equals `Lua.Sandbox.default()`. What scripts can call is the same.
  ([#643](https://github.com/deviceio/lua/pull/643))

### Also added

- `Lua.put_files/2` gives a state other files. When a file system of your own fails, `Lua.file_error/1` gives
  you the original error, and the new `:cause` of `Lua.RuntimeException` holds it when a write could not
  be saved. ([#616](https://github.com/deviceio/lua/pull/616))
- An Elixir function of yours that runs Lua must return the state it got back, or let the error, `throw` or
  `exit` go on. Otherwise text that Lua had not saved can be lost. For example, a function that catches an
  `exit`, runs more Lua that fails, and raises that error with the first stack trace drops the stopped script's
  unsaved text. See [Closing files](guides/files.md#closing-files). ([#643](https://github.com/deviceio/lua/pull/643))
- `Lua.new(stdout: fun)` gives your function what scripts print, instead of your stdout.
  See [What a script prints](guides/files.md#what-a-script-prints). ([#634](https://github.com/deviceio/lua/pull/634))
- The docs explain why a table or function must never be passed from one Lua state to another, and why a
  state should [stay in one process](`m:Lua#module-where-a-state-and-its-values-may-go`). The recipes in
  [Running untrusted scripts](guides/untrusted-scripts.md) and [Security and sandboxing](guides/sandboxing.md)
  set tighter limits, so compare yours if you copied one. ([#633](https://github.com/deviceio/lua/pull/633))
- The `Lua.new/1` docs now say that an exception of your own type reaches `pcall` as
  `error in host function`. ([#607](https://github.com/deviceio/lua/pull/607))

### Fixed

- A long list of plain values in a table constructor now obeys `:max_instructions` and
  `Lua.set_deadline/2`. Compile saved chunks again to get this. ([#603](https://github.com/deviceio/lua/pull/603))
- `require` and `Lua.load_file!/2` stop reading a file at `:max_source_bytes`. They used to read all of it before
  refusing it. ([#638](https://github.com/deviceio/lua/pull/638))
- `Lua.call_function/3` with `nil`, a boolean or a number as the function gives the normal Lua error, such as
  `attempt to call a nil value`. When one of your functions made the call and lets the error through, the
  error names that function. ([#606](https://github.com/deviceio/lua/pull/606))

## [1.2.0] - 2026-12-28

This release adds a garbage collector, so a Lua state that lives for a long time no longer has to grow
without end. It also gives you finer control over what scripts can call, and an easy way to pass structs
to a script and read them back. It fixes a [security problem in `require`](#security), and some changes
can break code that worked on 1.1.0: read [Upgrading to 1.2](guides/upgrading-to-1.2.md) before you
upgrade.

### Highlights

#### Garbage collection

Until now a state kept every table a script ever created, even when nothing used it any more. If you keep
one state for a long time, such as one per customer or per game world, it could only grow. Now it can
free what is no longer in use, between your calls and also during a long script:

```elixir
lua = Lua.new(gc: :auto)
{_, lua} = Lua.eval!(lua, "function handle(id) local request = {id = id}; return request.id end")

lua =
  Enum.reduce(1..200_000, lua, fn id, lua ->
    {[^id], lua} = Lua.call_function!(lua, [:handle], [id])
    lua
  end)

map_size(lua.state.tables)
# without gc: :auto    200013 tables, in a process of 50 MB
# with gc: :auto           22 tables, in a process of 0.01 MB
```

It is off unless you ask for it. ([#511](https://github.com/deviceio/lua/pull/511), [#575](https://github.com/deviceio/lua/pull/575))

Read more: [The full rules and `:telemetry` events, in `Lua.gc/2`](`Lua.gc/2`), [Memory over time](guides/untrusted-scripts.md#memory-over-time) and [What to check before you turn it on](guides/upgrading-to-1.2.md#if-you-turn-on-garbage-collection).

#### Weak tables

A cache normally keeps everything you put in it. With `gc: :auto`, a script can make a cache that
forgets an object once the rest of the script has. ([#582](https://github.com/deviceio/lua/pull/582))

```lua
local reports = setmetatable({}, { __mode = "k" })  -- "k": do not keep the keys alive

local user = { name = "Ada" }
reports[user] = "a long report about Ada"

user = nil          -- the script is done with this user
collectgarbage()
return next(reports)
-- with __mode       nil: the report is gone too
-- without __mode    the user and the report stay for as long as the cache does
```

Read more: [Weak tables, in `Lua.gc/2`](`m:Lua#gc/2-weak-tables`).

#### Choose what scripts can call

`Lua.Sandbox` replaces lists of blocked paths with names, written the way a script writes them. ([#534](https://github.com/deviceio/lua/pull/534))

```elixir
Lua.new(sandbox: Lua.Sandbox.allow("os.getenv"))              # the safe default, and one more
Lua.new(sandbox: Lua.Sandbox.only([:base, :string, :table]))  # nothing but these
```

Read more: [`Lua.Sandbox`](`Lua.Sandbox`) and [Security and sandboxing](guides/sandboxing.md).

#### Structs in, structs out

Name the fields a script may see with `Lua.Encoder`, and read a table back as a struct with
`Lua.decode!/3`. ([#549](https://github.com/deviceio/lua/pull/549), [#570](https://github.com/deviceio/lua/pull/570))

```elixir
defmodule User do
  @derive {Lua.Encoder, only: [:id, :name]}
  defstruct [:id, :name, :password_hash]
end

# In: the script gets a table with the two fields you named
lua = Lua.set!(Lua.new(), [:user], %User{id: 1, name: "ada", password_hash: "secret"})

{[seen, table], lua} =
  Lua.eval!(lua, """
  user.name = user.name:upper()
  return tostring(user.password_hash), user
  """, decode: false)

seen   # "nil"

# Out: the table becomes a struct again
Lua.decode!(lua, table, into: User)
# %User{id: 1, name: "ADA", password_hash: nil}
```

Read more: [Structs in, with `Lua.Encoder`](`Lua.Encoder`) and [Structs out, with `Lua.decode!/3`](`Lua.decode!/3`).

#### A time limit

`Lua.set_deadline/2` stops a script that runs too long. It is not exact, so also run untrusted scripts in
a process you can kill. ([#520](https://github.com/deviceio/lua/pull/520))

```elixir
Lua.new() |> Lua.set_deadline(100) |> Lua.eval!("while true do end")
# after 100 ms, raises "deadline exceeded"
```

Read more: [`Lua.set_deadline/2`](`Lua.set_deadline/2`), [What a script can spend](guides/untrusted-scripts.md#what-a-script-can-spend) and [When you still need a process](guides/untrusted-scripts.md#when-you-still-need-a-process).

### Performance

Most scripts run at about the same speed as on 1.1.0. These changed, and the
[guide](guides/upgrading-to-1.2.md#if-you-care-about-speed) has the rest:

- **Faster:** adding and removing 2,000 items on a table used as a stack (66 ms to 1.2 ms), finding text
  at the far end of a long string (62 to 8 microseconds), `Lua.new/1` (0.5 to 0.3 microseconds), and
  decoding lists of tables (20 to 35% less time). ([#528](https://github.com/deviceio/lua/pull/528), [#583](https://github.com/deviceio/lua/pull/583), [#586](https://github.com/deviceio/lua/pull/586), [#588](https://github.com/deviceio/lua/pull/588), [#590](https://github.com/deviceio/lua/pull/590), [#593](https://github.com/deviceio/lua/pull/593))
- **Slower:** appending to a string in a loop (up to about 6%, [#581](https://github.com/deviceio/lua/pull/581)), and creating closures and calling methods
  on objects (up to about 5%).

### Security

A script could read files through `require`: a Lua file ran, and for any other file the error message
quoted some of its lines. This affects 1.0.0 and 1.1.0, only if you enabled `require`, which is off by
default. If you did, and you run scripts you do not trust, upgrade.
[What to do](guides/upgrading-to-1.2.md#if-you-let-scripts-call-require). ([#526](https://github.com/deviceio/lua/pull/526))

### Breaking changes

[Upgrading to 1.2](guides/upgrading-to-1.2.md) says what to do about each of these.

**What scripts can reach**

- `require` finds no files until you set a path, and a script cannot change where it looks. ([#526](https://github.com/deviceio/lua/pull/526))
- Only `debug.traceback` and `debug.getinfo` are allowed by default. ([#527](https://github.com/deviceio/lua/pull/527))
- `require` follows `package.searchers`, `package.preload` and `package.loaded` as standard Lua does. ([#518](https://github.com/deviceio/lua/pull/518), [#559](https://github.com/deviceio/lua/pull/559), [#566](https://github.com/deviceio/lua/pull/566))

**Limits**

- Building strings, `load`, `require` and some other slow work cost more of `:max_instructions`. ([#507](https://github.com/deviceio/lua/pull/507), [#521](https://github.com/deviceio/lua/pull/521), [#529](https://github.com/deviceio/lua/pull/529), [#574](https://github.com/deviceio/lua/pull/574), [#581](https://github.com/deviceio/lua/pull/581))
- Source nested more than 200 levels deep does not compile. ([#563](https://github.com/deviceio/lua/pull/563), [#574](https://github.com/deviceio/lua/pull/574))
- Elixir functions that hold very large data are refused. ([#519](https://github.com/deviceio/lua/pull/519), [#529](https://github.com/deviceio/lua/pull/529))

**Numbers**

- Infinity and NaN reach Elixir as `:inf`, `:neg_inf` and `:nan`, and calculations that raised now return them. ([#532](https://github.com/deviceio/lua/pull/532))
- Floats become text with at most 14 digits: `0.1 + 0.2` prints as `0.3`. ([#558](https://github.com/deviceio/lua/pull/558), [#564](https://github.com/deviceio/lua/pull/564))

**Values between Elixir and Lua**

- Atoms, maps and structs are converted in error reasons and in the arguments of `Lua.call_function/3`.
  An atom that your function returns becomes a string. It used to raise. ([#497](https://github.com/deviceio/lua/pull/497), [#549](https://github.com/deviceio/lua/pull/549))
- Map keys that are not strings, numbers, booleans or atoms raise. ([#549](https://github.com/deviceio/lua/pull/549))
- `Lua.Table.deep_cast/1` returns a list only for a table with keys 1 to n. ([#568](https://github.com/deviceio/lua/pull/568))
- Some error messages are worded differently. ([#497](https://github.com/deviceio/lua/pull/497), [#549](https://github.com/deviceio/lua/pull/549), [#559](https://github.com/deviceio/lua/pull/559), [#564](https://github.com/deviceio/lua/pull/564), [#576](https://github.com/deviceio/lua/pull/576), [#579](https://github.com/deviceio/lua/pull/579))

**Running scripts**

- A bare `return` returns `[]`, not `[nil]`. ([#566](https://github.com/deviceio/lua/pull/566))
- Malformed string patterns raise. They used to answer "no match". ([#504](https://github.com/deviceio/lua/pull/504))
- Some library functions raise for a wrong argument that they ignored. ([#525](https://github.com/deviceio/lua/pull/525), [#564](https://github.com/deviceio/lua/pull/564))
- A misplaced `break` or `goto`, and `a # b`, no longer compile. ([#508](https://github.com/deviceio/lua/pull/508), [#563](https://github.com/deviceio/lua/pull/563), [#566](https://github.com/deviceio/lua/pull/566))
- `__unm`, `__len` and `__bnot` functions get two arguments, and numbers in `..` no longer use the string `__concat`. ([#548](https://github.com/deviceio/lua/pull/548), [#554](https://github.com/deviceio/lua/pull/554))
- `tostring` of a built-in function gives different text. ([#529](https://github.com/deviceio/lua/pull/529), [#559](https://github.com/deviceio/lua/pull/559))

### Changed

- The library has its first runtime dependency, [`:telemetry`](guides/upgrading-to-1.2.md#bump-the-dependency). ([#511](https://github.com/deviceio/lua/pull/511))
- Scripts you compiled and saved on 1.1.0 still run. Ones saved by 1.2.0 can report wrong
  errors on 1.1.0, so [keep the source](guides/upgrading-to-1.2.md#if-you-save-compiled-scripts). ([#586](https://github.com/deviceio/lua/pull/586))

### Also added

- Elixir functions that scripts call can return maps, lists of maps, functions, and structs with a `Lua.Encoder`. ([#497](https://github.com/deviceio/lua/pull/497), [#549](https://github.com/deviceio/lua/pull/549))
- `Lua.new(max_source_bytes: 100_000)` refuses longer source. It is off by default. ([#574](https://github.com/deviceio/lua/pull/574))
- `package.searchers`, which a script can extend to load modules from anywhere, and `package.config`. ([#559](https://github.com/deviceio/lua/pull/559))
- `config :lua, check_reloads: false` skips a check that `Lua.new/1` makes in development. ([#562](https://github.com/deviceio/lua/pull/562))
- Guides to [running untrusted scripts](guides/untrusted-scripts.md) and to
  [`require` and third-party libraries](guides/require-and-libraries.md). ([#546](https://github.com/deviceio/lua/pull/546), [#571](https://github.com/deviceio/lua/pull/571))

### Deprecated

- The `:sandboxed` and `:exclude` options of `Lua.new/1`, in favor of `:sandbox`. They work in every 1.x
  release and are to be removed in 2.0. ([#534](https://github.com/deviceio/lua/pull/534))

### Fixed

The [guide](guides/upgrading-to-1.2.md#if-you-worked-around-a-bug) has the full list.

- **Numbers:** `%` with floats could give a wrong remainder, and NaN was not always treated as a number. ([#517](https://github.com/deviceio/lua/pull/517), [#545](https://github.com/deviceio/lua/pull/545))
- **Pattern matching:** the `%f[set]` pattern works, and sets, repeats and `string.gsub` with a table
  follow Lua 5.3. ([#504](https://github.com/deviceio/lua/pull/504), [#507](https://github.com/deviceio/lua/pull/507))
- **Comparing and sorting:** `__eq`, `__lt` and `__le` always give a boolean, and `table.sort` uses `__lt`. ([#576](https://github.com/deviceio/lua/pull/576))
- **Control flow:** `goto` could jump to the wrong label. ([#563](https://github.com/deviceio/lua/pull/563))
- **State:** changes a Lua function made before it failed are kept, re-raising its error no longer refills
  the instruction budget, and a function used in another state no longer changes that state's variables. ([#521](https://github.com/deviceio/lua/pull/521), [#525](https://github.com/deviceio/lua/pull/525), [#578](https://github.com/deviceio/lua/pull/578))
- **`SafeLua` recipe:** if you copied it from the sandboxing guide,
  [copy it again](guides/upgrading-to-1.2.md#if-you-copied-the-safelua-recipe). ([#534](https://github.com/deviceio/lua/pull/534))
- **Source tools:** <code>Lua.AST.PrettyPrinter</code> writes source that parses back to the same tree, and
  a script with 16,000 functions compiles in 0.2 seconds, not 15. ([#499](https://github.com/deviceio/lua/pull/499), [#508](https://github.com/deviceio/lua/pull/508), [#539](https://github.com/deviceio/lua/pull/539))
- The library compiles without warnings on Elixir 1.20. ([#530](https://github.com/deviceio/lua/pull/530))

## [1.1.0] - 2026-12-22

This release makes the VM safer for scripts you don't trust. Size caps are on
by default, and the instruction and call-depth limits count work that used to
be free. Many places where scripts behaved differently from PUC-Lua 5.3 now
match it, and several operations no longer slow down badly on large inputs.

Scripts, limits or host code that worked on 1.0.2 can now raise, so read the
breaking changes before you upgrade.

### Upgrading from 1.0.2

Check these first:

- List functions such as `table.concat` and `table.sort` on more than 1,000,000 elements,
  and results of more than 5,000,000 nodes, now [raise by default](#changed-breaking-limits).
- `:max_instructions` and `:max_call_depth` [count more work](#changed-breaking-limits),
  so a limit you tuned closely may now be too low.
- `pcall` [hides the message](#changed-breaking-host-code) of an exception raised by your
  own functions. `:original` and `:state` on a `Lua.RuntimeException` changed too.
- `math.random` [has its own generator](#changed-breaking-host-code). It ignores
  `:rand.seed`. Once a state has drawn or seeded, evaluating from that same `%Lua{}`
  again repeats the numbers.
- `"abc":upper()`, and `...` outside a vararg function,
  [no longer compile](#changed-breaking-source-that-no-longer-compiles).
- `#nil` and `t[nil] = 1` [raise](#changed-breaking-scripts) instead of passing silently.
- Recompile any `Lua.Chunk` you stored outside the running node, for example with
  `:erlang.term_to_binary/1`. A chunk that uses `goto`, compiled by 1.0.2, raises
  `"goto target not found"` on this release, and the other way round.

### Changed (breaking): limits

The size caps below are on by default because most hosts run untrusted scripts. Every
limit is an option to `Lua.new/1`. Pass a larger number to raise it, or `:infinity` to
remove it:

```elixir
Lua.new(max_table_elements: 10_000_000, max_decode_nodes: :infinity)
```

#### List operations stop at 1,000,000 elements

The cap was fixed at 10,000,000. It is now the `:max_table_elements` option, and
these calls raise past it (#447):

| Function | Error |
| --- | --- |
| `table.concat`, `table.move` | `range too large` |
| `table.insert`, `table.remove`, when they shift elements | `range too large` |
| `table.sort`, with or without a comparator | `array too big` |
| `table.unpack` | `too many results to unpack` |
| `string.byte`, `utf8.codepoint`, `string.unpack` | also raise; they had no element cap before |

#### Decoding stops at 5,000,000 nodes

`Lua.eval!/3`, `Lua.decode!/2`, `Lua.decode_list!/2` and `Lua.get!/3` (unless given
`decode: false`) raise a `Lua.RuntimeException` ("decoded value exceeds
`:max_decode_nodes`") for a larger result. The value and each table entry count as one
node, shared or not, so a flat table of 5,000,001 entries raises. If you return large
results on purpose, raise the cap: `max_decode_nodes: 20_000_000`. (#445)

#### More functions respect `:max_string_bytes`

These used to build or write results past the default of 256 MiB:

- `table.concat`
- `string.gsub`, `string.format`, `string.pack`, `string.char`, `utf8.char`
- `os.date`, `print`, `debug.traceback`

They now raise `"resulting string too large"` before building the result, the same
catchable error as `string.rep` and `..`. (#426, #440)

#### More work counts against `:max_instructions` and `:max_call_depth`

A script near either limit may now exceed it. These used to be free:

- `goto` loops and metamethods
- work done before an error trapped by `pcall`
- every re-entry into Lua from native code: `pcall`, `table.sort` comparators,
  `gsub` callbacks, `__call`, `Lua.call_function/3`
- pattern matching, and stdlib calls whose work grows with their input, at one
  instruction per 16 units of work

Recursion through metamethods or native code raises `"stack overflow"` instead of
exhausting the host. A backtracking pattern raises `"instruction budget exceeded"`
instead of running for minutes.

Each of these needed a budget of 1,000 on 1.0.2 (#446, #447):

| 1,000-iteration loop | Budget needed now |
| --- | --- |
| empty | 1,000 |
| calls `pcall` | about 2,000 |
| calls an `__index` function | about 2,000 |
| fills a table, then sorts it with a comparator | about 10,000 |
| runs `string.gsub(("a"):rep(100), "a", "b")` | about 26,000 |

#### A state kept from a callback gets no fresh budget

Evaluating on a `%Lua{}` that a host function saved used to start its
`:max_instructions` count from zero. It now continues from the count inside the
callback, and can raise "instruction budget exceeded" early. Its call depth carries
over too, as on 1.0.2. To run more Lua later, use the state an evaluation returned
(#483):

```elixir
{_, lua} = Lua.eval!(lua, script)

Lua.eval!(lua, next_script)        # fresh budget
Lua.eval!(kept_state, next_script) # saved in a callback: continues the old count
```

### Changed (breaking): source that no longer compiles

#### `...` outside a vararg function is a syntax error

This used to compile, and `f()` saw no varargs:

```lua
local function f() return select('#', ...) end
```

It now fails, as in PUC-Lua, with
`cannot use '...' outside a vararg function near '...'` and the line of the `...`.
Declare the function with `...` as its last parameter, or pass the values as
arguments. Only such functions and the main chunk may use `...`; a nested function
can't use its parent's.

`Lua.eval!/3` raises a `Lua.CompilerException`, `Lua.parse_chunk/1` returns it, and
`load` returns `nil` plus the message. (#469)

#### `"\256"` and raw carriage returns in short strings are syntax errors

```lua
local s = "\256"
-- 1.0.2: the two characters "\25" and "6"
-- 1.1.0: decimal escape too large near '"\256"'
```

The limit is `\255`. For the old value, write `"\0256"` or `"\25" .. "6"`.

A bare CR inside `'...'` or `"..."` used to be part of the string and now gives
`Unclosed string literal`. Write `\r` or `\13`. A long string `[[...]]`, or a `\`
followed by the line break, still holds one. Both errors match PUC-Lua and report
the line they occur on. (#468)

#### A literal can't be called or indexed directly

```lua
local a = "abc":upper()   -- syntax error; write ("abc"):upper()
local b = "s"(f)          -- syntax error
local c = {}{}            -- syntax error

local t = {}
(f)(1)                    -- a new statement, as in PUC-Lua; 1.0.2 called the table
```

Only a variable, a call or a parenthesised expression takes a call, index or method
call, as in Lua 5.3 §3.4.10. Literals, table constructors, function expressions,
`...` and operator expressions don't. (#462)

### Changed (breaking): host code

#### `pcall` hides the message of a host exception

The message can quote host data, so `pcall` and `xpcall` no longer return it:

```elixir
lua = Lua.set!(Lua.new(), [:lookup], fn _args -> raise "no row for user 42" end)
{[false, message], _lua} = Lua.eval!(lua, "return pcall(lookup)")

# 1.0.2: message is "no row for user 42"
# 1.1.0: message is "error in host function"
```

Errors raised for the script pass through unchanged. To show a script your own
message, use `runtime_exception!/1` or return `{:error, reason}`; see "Errors" in
the `Lua.API` docs.

`Failed to encode ...` and `Failed to decode ...`, from `Lua.encode!/2` and
`Lua.decode!/2`, are host exceptions too and are hidden the same way. The
`Lua.RuntimeException` you rescue keeps the full text, but its `:original` is now an
`%ArgumentError{}` instead of a binary.

The same goes for a host function that returns a value Lua can't take, such as a pid or a
tuple; there `:original` was a keyword list. One case is unchanged: a `deflua` that
returns a map, a struct or a list of pairs without encoding it still gives a keyword list,
and `pcall` still sees the message. That message asks for `Lua.encode!/2` and doesn't
quote the value.

Update code that matched the old `:original`. (#443)

#### VM errors reach the host as VM errors

A float overflow, `math.log(-1)` or a malformed pattern used to be a
`Lua.RuntimeException` around a raw Elixir exception. Its fields are now:

| Field | 1.0.2 | 1.1.0 |
| --- | --- | --- |
| `:kind`, `:value` | `nil` | filled |
| `:line`, `:source` | `nil` | filled when known |
| `:original` | for example `ArithmeticError` or `FunctionClauseError` | `Lua.VM.RuntimeError`, `Lua.VM.ArgumentError` or `Lua.VM.TypeError` |

Errors no longer carry the VM state to the host either. When a top-level
`Lua.eval!/3` or `Lua.call_function!/3` raises, `:state` is `nil` on the
`Lua.RuntimeException` and on the exception in its `:original`. Inside a running
evaluation, or when evaluating a `%Lua{}` kept from inside a callback, a
`Lua.RuntimeException` carries the state it carried in 1.0.2.

Update code that matched the old `:original` or read that `:state`. (#483, #489)

#### `math.random` no longer follows the host's `:rand`

The generator is now part of the `%Lua{}` value. If you call `:rand.seed` to make
scripts reproducible, call `math.randomseed` in Lua instead.

Once a state has drawn a number or been seeded, evaluating from that same `%Lua{}`
again repeats the same numbers:

```elixir
{_, lua} = Lua.eval!(Lua.new(), "return math.random()")

for _ <- 1..4 do
  {[n], _lua} = Lua.eval!(lua, "return math.random(1000000)")
  n
end

# 1.0.2: four different numbers
# 1.1.0: the same number four times
```

Pass the returned state to the next evaluation, or seed per evaluation. (#442)

#### Booleans and NaN keep their type

Map keys `true` and `false` passed to `Lua.set!/3` used to become the strings
`"true"` and `"false"`. A script that read `t["true"]` must now read `t[true]`. (#422)

NaN is a number on both sides (#422):

- `type(0/0)` is `"number"`, `math.type(0/0)` is `"float"` and `tostring(0/0)` is
  `"nan"`.
- `Lua.decode!/2` returns `:nan` instead of raising.
- The atom `:nan` passed to `Lua.set!/3` or `Lua.encode!/2` becomes a NaN number, not
  the string `"nan"`.

### Changed (breaking): scripts

#### `#` raises on a value with no length

`#` on `nil`, a boolean, a number or a function returned `0`. It now raises
`attempt to get length of a <type> value`, as Lua 5.3 does. If a script relied on
`#nil == 0`, add a guard (#422):

```lua
local n = x and #x or 0
```

`#` on a string is always its byte count, as in PUC-Lua, whatever `__len` the string
metatable carries. (#458)

#### Storing under a nil or NaN key raises

All of these silently succeeded on 1.0.2 (#458, #460):

```lua
t[nil] = 1          -- table index is nil
rawset(t, nil, 1)   -- table index is nil
t = {[nil] = 1}     -- table index is nil
t[0/0] = 1          -- table index is NaN
rawset(t, 0/0, 1)   -- table index is NaN
```

The nil errors match PUC-Lua. Reading `t[nil]` still yields `nil`, and a `__newindex`
handler still receives a nil key.

#### Multiple assignment follows Lua's evaluation order

Every value, and the table and key of every indexed target, is evaluated before
anything is assigned, as Lua 5.3 §3.3.3 requires. The old order broke swaps of locals
and parameters:

```lua
local a, b = 1, 2
a, b = b, a           -- 1.0.2: 2, 2         1.1.0: 2, 1

local i, list = 3, {}
i, list[i] = i+1, 20  -- 1.0.2: sets list[4]  1.1.0: sets list[3]
```

Likewise `t, t.x = {}, 1` sets `x` on the old table. This includes a closure in a
target's table or key that captures a local an earlier target assigns. Assignments
whose targets don't depend on each other compile to the same code as before.
(#456, #459)

#### String functions stop ignoring some arguments

A numeric string was silently ignored as the start position of `string.find` and
`string.match`, the end position of `string.sub` and the limit of `string.gsub`. Now
it counts:

```lua
string.gsub("aaa", "a", "b", "1")   -- 1.0.2: "bbb", 3   1.1.0: "baa", 1
```

Other calls that used to return something now raise (#483, #489):

| Call | 1.0.2 | 1.1.0 |
| --- | --- | --- |
| `s:sub(i, {})`, or another end that is not a number | rest of the string | raises |
| `s:sub(i, math.huge)`, `s:sub(i, 1e19)` | rest of the string | `number has no integer representation` |
| `('x'):rep(-1e308)`, also `-1e100` and `-math.huge` | `""` | `number has no integer representation`, as in Lua 5.3 |
| `tonumber("10", "x")` | `nil` | raises |

For the rest of a string, write `s:sub(i)` or `s:sub(i, -1)`.

#### Bad arguments to some built-ins raise Lua errors

`rawget`, `rawset`, `rawequal`, `next`, `getmetatable`, `setmetatable`, `tostring`,
`tonumber` and `select` raise Lua's `"bad argument"` errors instead of an Elixir
exception or a silent default. (#443)

`tonumber("--1")` and `tonumber("--5", 10)` returned `1` and `5`. They now return
`nil`, as Lua does. (#444)

#### Upvalue numbers changed in the `debug` library

A closure now captures `_ENV` only if it uses a global, and at its first use, as in
PUC-Lua:

```lua
local n = 1
local function f() return n end
print((debug.getupvalue(f, 1)))   -- 1.0.2: _ENV   1.1.0: n
```

`debug.setupvalue(f, 1, v)` can therefore change a different variable than before.
Look upvalues up by name. Both functions are available in the default sandbox. (#433)

#### Some runtime errors report a different line

In a source with LF CR line breaks, or a lone CR inside a long comment, the line in a
runtime error and in `:line` now matches PUC-Lua. An error on the third line of an
LF CR source reported line 5 and now reports 3. (#468)

### Changed

- `:lua` now lists `:crypto` in `extra_applications`; `math.random` seeds from it. A
  release or an escript includes it through the application dependencies, and the
  Erlang/OTP install that builds it must provide `crypto`. (#442)
- A top-level `Lua.call_function/3` or `call_function!/3` starts from a fresh
  `:max_instructions` budget, like `Lua.eval!/2`, so you can call one kept `%Lua{}` any
  number of times. The call itself counts as one instruction and one level of
  `:max_call_depth`. A call from a host function during an evaluation still charges
  that evaluation. (#446)
- `table.sort` is now a merge sort. It calls a comparator O(n log n) times, not O(n²),
  and in a different order, which a comparator with side effects will notice. (#447)
- `string.gmatch` matches lazily, one match per iteration. (#447)
- A `string.gmatch` loop that runs to the end is faster, and its iterator is then
  dropped from the state, so running many such loops in one evaluation does not slow it
  down. (#490)
- `Lua.decode!/2` of nested tables takes about 40 to 70% longer than on 1.0.2, about
  0.2 µs more per nested record. That is the cost of the decode cap. (#445)

### Added

- `Lua.new/1` option `:max_table_elements` caps the elements one stdlib call may produce
  or walk, now also for `string.byte`, `string.unpack`, `utf8.codepoint` and
  `table.insert`/`remove`. On by default, at 1,000,000. (#447)
- `Lua.new/1` option `:max_decode_nodes` caps the expanded size of a decoded result. On by
  default, at 5,000,000. (#445)
- The public `:peek` field of `Lua.VM.Display.Table` can now be `:truncated`, for a table
  past `:max_decode_nodes` in a `decode: false` result. If you match `:peek` against a
  list, a map or `:circular`, add a clause for it. (#445)

### Fixed

#### Loops and closures

- A closure sees the current value of a local that a `for`, `while`, `repeat` or `goto`
  loop wrote before creating the closure, as in PUC-Lua. It used to read a stale one
  (#441):

  ```lua
  local x
  for i = 1, 2 do
    x = i
    local get = function() return x end
    print(get())   -- 1.0.2: 1, 1   1.1.0: 1, 2
  end
  ```

- A local declared after a loop could read a variable captured by a closure made inside
  the loop. After `for i=1,2 do fns[i]=function() return i end end`, `local x=10` followed
  by a closure returning `x` gave `2` instead of `10`. (#479)
- `for _ in it do`, or any generic `for` whose only expression is not a call, now calls
  that value as the iterator, with nil state and control values. It could run the wrong
  function or raise `attempt to call a nil value`, most visibly in a recursive local
  function iterating over itself. (#463)
- `for k, v in f, s do` starts with a nil control value. It could raise
  `invalid key to next`. A call or `...` in last position now fills the remaining state and
  control slots, and a parenthesised call such as `for x in (f()) do` is cut to its first
  value, as in Lua 5.3. (#465)

#### Sandbox limits

- Work done before an error that `pcall` or `xpcall` traps stays charged to
  `:max_instructions`, including an error from the library or one that passes through a
  host function. A script could refund it and run far past its budget. A host function that
  rescues an error itself and returns the state it was handed still drops that count.
  (#483)
- When a host function calls `Lua.eval!/2`, or evaluates a loaded chunk, on the state it
  was given and returns the result, that work is charged to the running budget instead of
  refreshing it. A top-level evaluation still starts with a fresh budget, and a callback
  that returns the state it was handed still drops the nested count, as on 1.0.2.
  (#466, #481)
- `math.random` and `math.randomseed` use a generator kept in the VM state, so a script can
  no longer reseed or draw from the host process's `:rand` state. (#442)
- Decoding walks a shared table once, not once per path, so a few tables referencing each
  other no longer expand exponentially after the script ends. (#445)
- Patterns raise `"too many captures"` past 32 captures and `"pattern too complex"` past
  200 nested backtracks, as in PUC-Lua. (#447)
- A `__call` chain through callable tables is hop-limited like `__index`. (#446)
- Converting a numeric string argument to a number counts against `:max_instructions` in
  proportion to its length. (#483)

#### Speed

The time these take used to grow with the square of their input or depth. It is now linear:

- Recursion that writes to a table at each level, or that passes through `__index`,
  `__newindex`, or an arithmetic, comparison, concatenation or length metamethod. (#492)
- `Exception.message/1` on an error that left deeply nested `Lua.call_function!/3`
  callbacks. It took about 5 seconds at 50,000 levels. The message is unchanged. (#493)
- Passing many values through a call (`table.unpack`, `...`). (#447)
- Converting long numerals in `tonumber`, string arithmetic and `string.pack`. A long
  integer literal also no longer makes `Lua.parse_chunk/1` raise `ArithmeticError`. (#444)

#### Errors

- `pcall` and `xpcall` keep the writes a function made before the error they trap, as in
  PUC-Lua. Writes were lost when the error came from inside the library, such as a
  malformed pattern or a float overflow, or from a host function. `Lua.call_function/3`
  also keeps them when a host function raised. (#483, #489)
- Errors raised inside the VM or standard library reach `pcall` and `xpcall` with a Lua
  message instead of an Elixir one (#483):
  - A missing or malformed pattern gave "no function clause matching ...".
  - An `__index` or `__newindex` that is neither a table nor a function gave "no case clause
    matching ...".
  - `math` functions outside their domain or range, and `os.difftime`, gave "bad argument in
    arithmetic expression". They now say "number out of range".
- `os.date` raises a Lua error for an out-of-range time instead of an Elixir
  `ArgumentError`. (#443)
- Line numbers in syntax errors match `luac`. A CR, an LF CR pair and a CR LF pair each count
  as one line break everywhere, including after `\z` in a string and in comments. (#468)

#### Strings, numbers and dates

- More functions accept a numeric string where Lua 5.3 takes a number: the positions of
  `string.sub` and `string.byte`, the count and separator of `string.rep`, the arguments of
  `string.char` and the numeric specifiers of `string.format`. `string.sub` also accepts a
  float with an integer value, such as `2.0`, as a position. (#483)
- `string.pack` accepts any numeral string for an integer argument, such as `" 0x10 "` or
  `"1e2"`. It took only decimal integer strings. (#444)
- `tonumber` accepts a base written as a string, as Lua 5.3 does: `tonumber("10", "16")` is
  `16`. (#483)
- `string.find` searches for a pattern with no special character as text, as Lua 5.3 does.
  `("a"):find(")")` returns `nil` and `("a)"):find(")")` returns `2, 2`; both failed. (#483)
- `math.type` and `math.tointeger` ignore extra arguments instead of failing. (#483)
- `%` with a very large dividend or a very small divisor returns the remainder instead of
  failing: `1.7976931348623157e308 % 3` is `2.0` and `1.0 % 5e-324` is `0.0`. (#483)
- Numerals past the double range are `math.huge`, which is `1.0e308` in this VM. The literal
  `1e400` was a compile error and `tonumber("1e400")` was `nil`. (#444)
- Malformed hexadecimal numerals such as `0x.` and `0x1p` are a "Malformed number" parse
  error; those two were `0.0` and `1.0`. Hexadecimal floats are now correctly
  rounded. (#444)
- `os.time` normalises out-of-range fields the way C `mktime` does instead of raising a
  `MatchError`: `day = 0` is the last day of the previous month, `month = 13` is January of
  the next year. (#439)
- `os.time` validates fields like PUC-Lua: `field 'X' is not an integer`, or
  `field 'X' is out-of-bound` for one outside the C `int` range. (#439)

#### Host API and `print`

- `print` no longer crashes on a string that is not valid UTF-8, such as `string.char(255)`
  or the result of a `string.gsub` that splits a multi-byte character. (#467)
  - A Unicode device (the usual stdout, `capture_io`) can't take an invalid byte, so each is
    written as the Latin-1 character with that value: `string.char(255)` prints `ÿ`, not
    byte `ff`. Valid UTF-8 in the same call is unchanged.
  - A byte (latin1) device gets the string's bytes exactly as Lua writes them. This also
    fixes `print("日本")` raising there, and `print("é")` writing `e9` instead of `c3 a9`.
- Passing a decoded table (a list of `{key, value}` pairs) back to `Lua.set!/3` or
  `Lua.encode!/2` raises a `Lua.RuntimeException` that says to build a map with `Map.new/1`,
  instead of a bare `FunctionClauseError`. (#421)
- `Lua.set!/3` raises a `Lua.RuntimeException` (`Failed to encode ...`) for a value it cannot
  encode, such as a pid, instead of a bare `FunctionClauseError`. (#422)

## [1.0.2] - 2026-07-28

### Changed
- `Lua.new/1` is ~60x faster for the default configuration — 36.7µs down to
  0.6µs median, with per-call allocation down from ~92KB to under 1KB — and
  ~5.5x faster when a custom sandbox is passed (36.0µs down to 6.5µs), as
  measured by `benchmarks/vm_new.exs` under `mix run`
  ([full figures](https://github.com/tv-labs/lua/blob/main/bench_results/versions-2026-07-28.md)).
  Installing the
  standard library is pure and deterministic, so the boot-time VM template is
  now built once per node and memoized in `:persistent_term`; every later
  `Lua.new/1` starts from the shared template copy-on-write. In `:interactive` mode (dev, IEx, tests) the
  cache self-invalidates when the modules that built it are recompiled; hosts
  that hot-load new code in `:embedded` mode (releases) can force a rebuild
  with `Lua.VM.Bootstrap.reset/0` (#398).
- The VM dispatcher and call convention were reworked to cut per-call and
  per-iteration overhead: register files are built in a single allocation with
  static-arity opcodes and `call_self` fusion (#405), and the dispatcher trims
  work on the hot path for calls and loop iterations (#401).
- The compiler gained a peephole pass that emits fused and constant opcodes
  (#403), and now does more work once at compile time: node ids are stamped a
  single time (#416), scope resolution is keyed by node id with deduplicated
  upvalue descriptors (#400), and the lexer slices tokens directly from the
  source binary instead of building per-character position maps (#399).

### Fixed
- Comments between a bare `return` and its terminator (`end`, `until`, or
  end-of-chunk) now parse instead of raising a syntax error (#418).
- Lua patterns honour the `^` anchor in `string.gsub` and treat a leading `^`
  as a literal caret in `string.gmatch`, matching Lua 5.3 semantics (#406).
- Encoding or decoding cyclic tables at the eval boundary no longer recurses
  unboundedly (#407).

## [1.0.1] - 2026-07-16

### Fixed
- Parser and lexer errors for non-ASCII source are now valid UTF-8. An
  unexpected multibyte character (or a non-ASCII byte inside a comment, string,
  or long string) was matched one byte at a time, so the error message kept
  only the UTF-8 lead byte and produced a mangled, non-UTF-8 string. The lexer
  now carries the full codepoint, and the message reads
  `Unexpected character: … (U+XXXX)`. A genuinely invalid UTF-8 lead byte is
  reported separately as `Invalid byte 0xXX` with an encoding-check suggestion.
- Every string field of `Lua.Parser.Error.to_map/1` is now valid UTF-8 and safe
  to `Jason.encode!/1`, even when the offending token is non-ASCII or malformed
  — invalid bytes are scrubbed via `String.replace_invalid/1` (#395).

## [1.0.0] - 2026-07-15

The first stable release on the Elixir-native Lua 5.3 VM, culminating the
`1.0.0-rc.0` through `rc.3` series. Upgrading from the last public release,
`0.4.0`? See [Migrating to 1.0](guides/migrating-to-1.0.md) for the full
walkthrough. The changes below are those since `rc.3`.

### Added
- `Lua.format_exception/1` renders a `Lua.RuntimeException` or
  `Lua.CompilerException` as the rich, human-readable report — location, source
  context, stack trace, and suggestions — with ANSI color when
  `IO.ANSI.enabled?/0` is true. This is the report `mix lua.eval` prints (#393).
- `Lua.RuntimeException.to_map/2` and `Lua.CompilerException.to_map/1` expose a
  wire-safe structured representation (no ANSI) for JSON payloads, structured
  logs, and UI-facing error reporting (#393).

### Changed
- Elixir callbacks now receive the public `Lua.t` (`%Lua{}`) as their state
  argument **regardless of how they enter the VM**. Previously a two-arity
  callback (`fn args, state -> {results, state} end`) got a `%Lua{}` when set
  at a path or loaded via `deflua`/`Lua.load_api/2`, but the raw internal
  `Lua.VM.State` when it reached the VM as an encoded value — nested inside a
  value passed to `Lua.set!/3`, or produced by `Lua.encode!/2`. Those paths
  now wrap the state consistently and validate the callback's return value, so
  the same closure behaves identically everywhere. Code relying on the rc.3
  raw-state behaviour (or a `%Lua{state: raw}` workaround) should drop the
  workaround (#379).

<!-- A50: API pre-freeze fixes — breaking-before-1.0 changes are called out
     explicitly so they never surprise anyone after the surface freezes. -->

### Changed (breaking, before 1.0 freeze)
- Encoding a bare Elixir struct now raises. Previously `Lua.encode!/2` (and
  `Lua.set!/3`) matched a struct as a plain map and silently encoded a Lua
  table carrying a `"__struct__"` key — a lossy, accidental conversion.
  Convert structs explicitly first (e.g. `Map.from_struct/1`), selecting the
  fields Lua needs. This lands before 1.0 so the planned `Lua.Encoder`
  protocol (#341) can be added without breaking a behaviour people relied on.
- Removed the `is_mfa` guard from `Lua.API`. It was a Luerl-era compatibility
  shim that always returned `false` and was imported into every `use Lua.API`
  module; the VM has no MFA references. Remove any `when is_mfa(value)` clauses
  (they never matched).
- **The public runtime exception is now solely `Lua.RuntimeException`.** The
  five internal VM error structs — `Lua.VM.RuntimeError`, `Lua.VM.TypeError`,
  `Lua.VM.ArgumentError`, `Lua.VM.AssertionError`, `Lua.VM.InternalError` — are
  no longer part of the public surface. They are wrapped into
  `Lua.RuntimeException` before crossing any API boundary, so the whole public
  exception surface is just `Lua.RuntimeException` (runtime failures) and
  `Lua.CompilerException` (compile-time failures). To discriminate a runtime
  failure, read the wrapper's new `:kind` field
  (`:error | :type | :argument | :assertion | :internal`); the underlying VM
  struct remains available on `:original`.
- The public `{:error, _}`-returning APIs now hand back the exception struct
  uniformly, instead of a pre-rendered message string, so callers own
  rendering (`Exception.message/1`) and can pattern-match the concrete error.
  - `Lua.call_function/3` returns `{:error, exception, lua}` where `exception`
    is always a `Lua.RuntimeException`. The raised Lua value (`error(42)`, a
    table, `nil`, `false`) is preserved on `:value`, matching what `pcall`
    hands back inside Lua, with the category on `:kind` and the underlying VM
    struct on `:original`. Code matching on a string reason should switch to
    the exception (or call `Exception.message/1` on it).
  - `Lua.parse_chunk/1` returns `{:error, %Lua.CompilerException{}}` instead of
    `{:error, [String.t()]}`. Call `Exception.message/1` to render the full,
    human-readable report; the `:errors` field carries the bare, ANSI-free
    messages for programmatic inspection.
- Lua exceptions render their message lazily at `Exception.message/1` call
  time, so the `:message` **struct field** is `nil` on the
  `Lua.RuntimeException` wrapper when it wraps an internal VM exception (and on
  the internal VM structs themselves). Read the message through
  `Exception.message/1` (the idiomatic accessor) rather than the `e.message`
  field. `Exception.message/1` returns a plain, single-line, ANSI-free string
  (safe for `Logger` and error trackers); the rich, ANSI-gated report —
  location, source context, stack trace, and suggestions — is available via
  `Lua.format_exception/1`. Likewise `Lua.CompilerException`'s `:errors` field
  now holds bare, ANSI-free messages rather than the fully formatted (and
  previously ANSI-colored) diagnostics (#384, #393).

### Changed
- `Lua.new/1`'s `:max_string_bytes` now accepts `:infinity` for no limit,
  making it uniform with its siblings `:max_call_depth` and
  `:max_instructions`.
- `Lua.CompilerException` no longer has a `:state` field. It was never
  populated (always `nil`); `:errors` carries all the formatted diagnostics.

### Fixed
- Lua exception messages no longer leak ANSI escape codes (and multi-line rich
  rendering) into non-terminal sinks such as log files, container stdout, or a
  Sentry/AppSignal title. Messages were formatted eagerly during VM execution —
  where `IO.ANSI.enabled?/0` is true — freezing escape codes into the struct
  that survived long after the TTY gate. `Exception.message/1` now returns a
  plain, ANSI-free, single-line message; the rich, ANSI-gated report lives in
  `Lua.format_exception/1`, where the gate is evaluated at call time — where the
  report is actually written (#384, #393).
- `Lua.eval!/3` now accepts a `:source` option when evaluating a pre-compiled
  `Lua.Chunk`, matching the string-script clause. Previously
  `eval!(lua, chunk, source: "x")` raised via `Keyword.validate!`. For a chunk
  the option is accepted but ignored — the chunk already carries the source
  name it was compiled with.
- `Lua.encode!/2` now maps Elixir `nil` to Lua `nil` instead of the string
  `"nil"`. Previously top-level `nil` fell into the atom-encoding head and
  became `"nil"`, which is truthy in Lua — silently inverting `if not value
  then ...` checks and breaking `return nil, "reason"` error patterns. The
  round trip `decode!(encode!(nil))` is now lossless, matching the existing
  behaviour for `nil` inside tables and function result lists (#374).
- `string.rep` now sizes its allocation to the actual result length instead of
  the raw repeat count, so a large count paired with an empty or short string
  (e.g. `string.rep("", 1e9)`) no longer over-allocates or trips the
  string-size guard spuriously. The guard still refuses genuinely oversized
  results (#376).

### Documentation
- The Lua 5.3 official test suite now passes **20/29** files. The 9 excluded
  files are deliberate, documented exclusions rather than open bugs:
  - **Filesystem / subprocess non-goals** — `main`, `files`, `attrib`,
    `verybig` (shell-out, file I/O, and filesystem `require`, which a
    sandboxed embedded VM does not support).
  - **Capability non-goals** — `coroutine`, `db` (the full
    continuation/coroutine model and the full `debug` library).
  - **Perf-bound, revisit in 1.0.x** — `big`, `closure` (run past the suite
    timeout on the BEAM tuple-copy ceiling; the VM results are correct).
  - **PUC error-wording divergence** — `errors` (our structured error
    messages diverge from PUC-Lua's exact strings).

## [1.0.0-rc.3] - 2026-06-15

The fourth release candidate for `1.0.0`. It builds on rc.2 with a
structured parse-error API for tooling, conformant `goto`/`label` on
both VM engines, several order-of-magnitude performance wins on the
table and recursive-call paths, and a batch of parser error-location
and protected-call error-value fixes. All public API changes are
additive — nothing from rc.2 is broken.

### Added
- `Lua.Parser.parse_structured/1` returns `{:ok, Chunk.t()} | {:error,
  [%Lua.Parser.Error{}]}`, exposing the parser's rich structured error
  data directly instead of as a pre-formatted ANSI string — a stable
  contract for editors, LSPs, and web frontends that render parse errors
  in their own UI. `Lua.Parser.Error.to_map/1,2` emits a
  JSON-serializable map with the **same wire shape** as
  `Lua.VM.ErrorFormatter.to_map/3` (`type`, `message`, `source`, `line`,
  `call_stack`, `source_context`, `suggestion`, `error_kind`), so parse
  and runtime errors can flow through a single renderer; the `^` pointer
  column now lands on the real offending token (#363).
- `Lua.new/1` accepts `:max_instructions` (default `:infinity`), bounding the
  number of VM instructions a single evaluation may execute. Exceeding the
  budget raises a catchable `"instruction budget exceeded"` runtime error,
  giving a deterministic CPU bound without wrapping each call in a host
  `Task` plus wall-clock timeout. Enforced at loop back-edges and call
  boundaries on both the interpreter and compiled-dispatcher paths via a
  single `Lua.VM.State.tick!/2` call that is a true no-op at `:infinity`
  (no increment, no struct rebuild), so the default `:infinity` carries no
  per-opcode cost; the budget is fresh per top-level evaluation and
  recoverable via `pcall` (#320).

### Performance

- **Register tuples are sized to an honest peak, with no slack buffer, on
  both VM engines (#312, #324).** Both the interpreter (`call_function/3`,
  the `:call` opcode, `call_value/5`) and the dispatcher
  (`init_callee_regs/4`) used to over-allocate every call frame's register
  tuple — the interpreter with a `+16` buffer, the dispatcher with the `+16`
  slack #347 added. On call-dense, work-light code (naive `fib(30)` most
  visibly, ~25%+ slower than rc.0) that per-frame over-allocation dominated.
  Both buffers existed to mask a latent codegen bug: `max_registers` could
  undercount the true register peak for some deeply-nested expression
  shapes. Codegen's new `instruction_peak/1` backstop makes `max_registers`
  honest (it counts every statically-fixed destination the emitted stream
  writes), so both engines now size to exactly `max(max_registers,
  param_count)` and grow on demand only for runtime-dynamic writes (vararg
  spread, multi-return distribution). The interpreter path is ~26% faster
  on `fib(25)` (closing the dispatcher–interpreter gap to ~1.02×), and
  `fib(30)` on the dispatcher improves from ~1.32× slower than Luerl to
  ~1.11× (Apple M-series, drift-controlled), with no other workload slower.
- **Recursive-call path closes the fibonacci gap with Luerl (#360).**
  Two profiler-driven fixes: call frames defer name decoding (a flat
  3-tuple `{source, line, name_hint}` decoded lazily at the cold
  traceback/`debug.getinfo` readers instead of an eager 4-key map per
  call), and codegen reclaims the register window after single-result
  calls so sibling calls reuse freed registers (`fib` drops from
  `max_registers = 10` to `6`, shrinking every per-frame `setelement`).
  `fib(30)` goes from ~1.18× slower than Luerl to ~1.03× (within run-to-run
  noise) and total allocations fall ~26%.
- **`#t` is now O(1) on tables with no holes (#350).** Lua tables cache
  their array-sequence border, so the length operator no longer rescans
  the array part on every read. Append loops (`t[#t+1]=v`,
  `table.insert(t, v)`) collapse from O(n²) to O(n) — **−98%** at n=2000
  (21.96 ms → 0.44 ms). The cache is only re-established when `1..n` is
  provably dense, so holey tables fall back to a correct scan.
- **`pairs` over hash-keyed tables is O(n), not O(n²) (#349).**
  `lua_next` memoizes the hash-key iteration order on the first step of
  an iteration, making each subsequent `next` O(1) instead of rescanning
  from the front. Iterating a large string-keyed table improves **−92.5%**
  at n=2000 (11.43 ms → 0.86 ms), with the gap widening as n grows.
- **Bitwise opcodes (`band`/`bor`/`bxor`/`shl`/`shr`) and `set_list`
  multi-return tails now compile on the dispatcher (#347)** instead of
  falling back to the interpreter, closing dispatcher coverage gaps. The
  micro-benchmark delta is noise-dominated; this is a coverage fix, not a
  measurable speedup.

### Fixed
- **`goto`/`label` are conformant on both VM engines (#364).** The
  interpreter previously resolved labels with a forward-only scan, so
  backward jumps (manual loops), `continue`-style jumps out of an `if`,
  and break-style jumps out of a loop all raised "goto target not found".
  Labels are now resolved ahead of execution on both the interpreter
  (`Lua.Compiler.GotoResolution`) and the compiled dispatcher
  (`Bytecode.resolve_gotos/2`), closing open upvalues at the block-exit
  level per Lua 5.3 §3.3.4. (One dispatcher gap remains: short-circuit
  `and`/`or` still falls back to the interpreter.)
- **Parse errors are reported at the real offending token (#357, #365,
  #366).** A syntax error deep inside a function-call argument list — e.g.
  an unclosed `(` several lines down — was blamed at the call's opening
  line instead of where the mistake actually is. The parser no longer
  swallows a committed deep error to "recover" a partial argument list,
  and position-independent error shapes (`bare_expression`,
  `invalid_assign_target`, `unclosed_delimiter`, `unexpected_end`) always
  propagate. Unclosed tables and empty bracket lists now blame the opening
  delimiter with an "add a closing X" suggestion, matching the convention
  calls and indexes already followed.
- **`Lua.call_function/3` returns the terse Lua error value for
  `ArgumentError` (#354).** A missing `error_value/1` clause let
  `ArgumentError` fall through to `Exception.message/1`, embedding ANSI
  codes and the `at <source>:<line>:` header in the reason returned by
  `call_function/3` and `pcall`/`xpcall`. It now returns the §6.1-faithful
  terse string (e.g. `"bad argument #1 to 'pairs' (table expected, got
  string)"`); `call_function!/3` remains the escape hatch carrying the
  structured exception.
- **Compiled-chunk errors attribute the correct source line (#355).** The
  dispatcher baked per-call source lines into the call opcodes, so native
  raise sites (`pairs("asdf")`, `error("boom")`) in compiled chunks now
  include the line in their §6.1 prefix instead of omitting it. The hot
  path is unchanged (same single tuple-read per call).
- **Freshly `require`d modules now appear in `pairs(package.loaded)`
  (#356).** `cache_module_result/3` wrote `Table.data` directly, bypassing
  the iteration-order bookkeeping, so a required module was reachable by
  direct index but never enumerated. Routing the write through
  `Table.put/3` fixes the enumeration.
- **`tostring` on a function now returns a `function: 0x...` address**
  instead of the bare string `"function"`, matching PUC-Lua's
  `tostring(print)`-style output (builtins render as
  `function: builtin: 0x...`). The address is a deterministic
  per-value pseudo-pointer. Table rendering (`table: 0x...`) is
  unchanged. `type(f)` still returns `"function"`.

## [1.0.0-rc.2] - 2026-06-10

The third release candidate for `1.0.0`. It builds on rc.1 with a major
table-storage performance win, two non-standard `os` epoch helpers, and
a batch of protected-call and error-value correctness fixes that bring
`pcall` / `xpcall` and `Lua.call_function/3` in line with Lua 5.3 §6.1.
The public API is unchanged from rc.1.

### Performance

- **Split-storage tables (Erlang `:array` + map)** — dense
  positive-integer keys (`1..n`) now route to an Erlang `:array` for
  O(1) functional read/write and dense iteration ordering, while
  strings, sparse/non-positive integers, and other key types stay in
  the hash map with the existing iteration bookkeeping (#328).
  String-keyed reads (globals, fields, metatable lookups) are unchanged.
  Table-heavy workloads improve **28–37%** at n=1000 (Apple M4, `lua`
  chunk path): Build **−36%**, Iterate/Sum **−36%**, Map+Reduce
  **−37%**, Sort **−28%**. Build, Iterate, and Map+Reduce now beat
  Luerl; Sort closes most of the gap.

### Added

- **`os.time_ms()` and `os.time_us()`** — non-standard extensions
  returning the current epoch in milliseconds / microseconds, for
  programs that need sub-second precision (`os.time()` is unchanged and
  still returns whole seconds). Both are current-time-only and are
  documented as extensions not present in PUC-Lua (#340).
- The `os.clock()` monotonic origin is now seeded in `install/1` rather
  than lazily on the first call, so elapsed time is measured from a
  stable startup point instead of drifting to whenever a program first
  happened to call `os.clock()` (#340).

### Fixed

- **`deflua/2` guarded heads register under their real name** (#344). A
  guarded head with no state argument
  (`deflua clamp(a) when is_integer(a)`) was registered under the name
  `:when` instead of `clamp`, making it uncallable from Lua (calling it
  raised an undefined-function error). The macro now unwraps the `:when`
  AST node to reach the real name, matching the `deflua/3` (state-arg)
  variant, which was never affected.
- **`Lua.call_function/3` returns the terse Lua error value, not the terminal
  render** (#336). Its `{:error, reason, _}` previously surfaced the
  terminal-formatted error string — ANSI escape codes, the `at <source>:<line>:`
  header, the `Suggestion:` block, stack-trace frames, and a doubled
  `Lua runtime error: … runtime error:` prefix — where a programmatic value was
  expected. `reason` is now exactly what `pcall` hands back (§6.1): the
  `source:line:`-prefixed message for string errors, and the raw value
  (table/number/`nil`/`false`) passed through verbatim for non-string error
  objects. Note `reason` may therefore now be a non-string Lua value. The
  raising variant `Lua.call_function!/3` is unchanged — it still raises a
  `Lua.RuntimeException` carrying the rich formatted render.
- **`pcall` passes the raised error value through as-is** (#334). Per Lua 5.3
  §6.1, `error(value)` raises an arbitrary Lua value and `pcall` returns it
  verbatim as its second result — previously non-string values were
  stringified (`error({code = 1})` came back as `"table: 0x..."`). Structured
  error objects, numbers, booleans, and `nil` now survive `pcall`/`xpcall`,
  and the `xpcall` message handler receives the untouched value. String
  messages gain the reference `source:line:` position prefix (suppressed by
  `error(msg, 0)`); note `pcall`'s second result may therefore now be a
  non-string Lua value. Host-facing `Lua.VM.RuntimeError` rendering is
  unchanged.
- **Protected calls no longer roll back heap effects** (#331). When a function
  called via `pcall`/`xpcall` (or `Lua.call_function/3` from Elixir) raised an
  error, mutations made before the error — global writes, table field updates,
  upvalue assignments, metatable changes — were silently discarded, diverging
  from reference Lua. VM exceptions now carry the raise-time state, and
  protected-call boundaries recover it: heap state is kept, control state
  (call stack, open upvalues) unwinds. The `xpcall` message handler now also
  observes those mutations, matching PUC-Lua's handler semantics.

### Known issues

- **Deep recursion is ~25% slower than rc.0.** Carried forward from
  rc.1: the configurable call-depth limit (#283) adds per-call
  bookkeeping that recursion-dense workloads (e.g. naive `fib(30)`) pay
  in full. Workloads that do real work per call are unaffected or
  faster. This remains a deliberate safety/speed tradeoff for the RC and
  will be addressed before `1.0.0` final.

## [1.0.0-rc.1] - 2026-06-02

The second release candidate for `1.0.0`. It builds on rc.0 with a new
`os` and `utf8` standard library, richer `debug` and error introspection,
a sizeable `string.format` and `table` performance pass, and a batch of
correctness fixes around upvalue lifetimes and Lua 5.3 semantics. The
public API is unchanged from rc.0.

### Performance

A focused pass on the two hottest stdlib areas and the VM dispatcher.
Numbers are pre-compiled-chunk throughput vs. rc.0, full Benchee runs on
the same machine (Luerl and PUC-Lua used as drift controls, ±3%):

- **`string.format` rewritten around iolist accumulation** — literal runs
  and padding are appended to an iolist instead of repeatedly concatenating
  binaries, format flags are parsed once and dispatched on the integer
  specifier, and float conversion goes through `io_lib.format` (#299, #317,
  #319, #316). The literal-heavy path is **+143%** (now ~2.7× faster than
  Luerl); width-flagged specifiers **+83%**; many-specifier strings **+26%**.
- **Plain-table `table.sort` / `table.concat` fast paths** for the common
  array-like case, with batched write-back in the sort path (#299, #318).
  `table.sort` is **+35%** at n=1000; `table.concat`-based string building
  is **+66%**.
- **Expanded VM dispatcher coverage** to closures, varargs, multiple
  returns, numeric/generic loops, `self` method calls, concat, and table
  opcodes (#275, #277). Object-oriented method dispatch is **+41%** (now
  faster than Luerl).
- **Batched table-literal construction** through `Table.put_many/2` in a
  single pass instead of element-by-element (#321).

### Added
- `os` standard library, sandboxed: `time`, `clock`, `date`, `difftime`,
  `getenv` (no-op), and friends, with host-affecting calls neutered (#289).
- `utf8` standard library, plus aligned integer-arithmetic error wording
  (#258).
- `debug` introspection: upvalue name tracking with `debug.getupvalue` /
  `debug.setupvalue` (#285), and `debug.getinfo` now populates `name` /
  `namewhat` from the call site (#290).
- Position captures `()` in patterns across `find` / `match` / `gmatch` /
  `gsub` (#288).
- Configurable maximum call depth to bound recursion (#283).
- Allocation-bomb DoS hardening with documented sandboxing limits (#305).
- Structured error data on runtime errors (#246); arithmetic and bitwise
  type errors now thread operand hints into the message (#270).

### Changed
- Rendered errors now lead with the source location, and ANSI colour is
  gated on whether output is a TTY (#304).
- Broader Lua 5.3 official test suite coverage: triaged and promoted
  `literals` / `goto` / `events` / `nextvar`, and narrowed the remaining
  skips (`pm`, `gc`, `constructs`) to precise sub-ranges (#251, #282, #287,
  #294, #295).
- README rewritten for 1.0 positioning with a quickstart and tour (#298),
  runnable embedding examples under `examples/` (#300), and `@spec` / type
  definitions across the public API (#301).

### Fixed
- Open upvalues are now closed at the exit of `do`, `if`, `while`, `for`,
  and `repeat` blocks (#286, #303), and the caller's `open_upvalues` are
  restored after a nested execution returns (#245).
- `require` no longer leaks the loaded module's `open_upvalues` map back
  to the calling chunk. Loading a module whose body created closures over
  its own top-level locals could alias the caller's locals to stale inner
  upvalue cells, breaking real-world libraries (e.g. `luassert.assertions`,
  `luassert.array`, `luassert.spy`) that follow the pattern
  `local x = require(...)` → many `local function` defs → `x:method(...)`.
  As a side effect, `Lua.call_function/3` (public API) now preserves the
  caller's `open_upvalues` across calls (#244).
- Integer divide and modulo by zero now match PUC-Lua semantics (#292).
- `table.unpack` rejects oversized ranges instead of attempting a huge
  allocation (#293).
- `gsub` validates its replacement string and value (#291).
- A parenthesised call or vararg now adjusts to a single value (#278).
- Function-declaration head names resolve during scope analysis (#274).
- `obj:method(...)` calls expand multiple values in the argument list
  (#248).
- `require()` converts dotted module names to path separators (#242).

### Known issues
- **Deep recursion is ~25% slower than rc.0.** The configurable call-depth
  limit (#283) adds per-call bookkeeping that recursion-dense workloads
  (e.g. naive `fib(30)`) pay in full. Workloads that do real work per call
  are unaffected or faster. This is a deliberate safety/speed tradeoff for
  the RC and will be addressed before `1.0.0` final.

## [1.0.0-rc.0] - 2026-05-26

This is the first release candidate for `1.0.0`. The library has been
rewritten on a new Elixir-native Lua 5.3 virtual machine, and the public
API is intended to be stable. Please report any regressions before final.

### Added
- New Elixir-native Lua 5.3 virtual machine: lexer, parser, compiler, and
  register-based executor, with no Erlang or C dependencies.
- Standard library: `string` (including `string.format` width/precision,
  `string.pack`/`unpack`/`packsize`, and the full pattern engine for
  `find`/`match`/`gmatch`/`gsub`), `table`, `math` (including `math.fmod`),
  `debug`, `io` stubs (sandboxed), `os` (sandboxed), `package`/`require`.
- `_G` global table and Lua 5.3 `_ENV` semantics for global access.
- Full metamethod dispatch: `__index`, `__newindex`, `__call`, plus the
  arithmetic, comparison (including `~=` via `__eq` and `<=`/`>=` falling
  back through `__lt`), length, concat, and `tostring` metamethods.
- Varargs (`...`), multiple returns, generic `for`, `goto`/`label`, `break`,
  protected calls (`pcall`, `xpcall`).
- `userdata` support for passing arbitrary Elixir terms across the boundary.
- Beautiful Lua-style stack traces and error messages with source line
  tracking. Every runtime error carries line and source info (#214, #215),
  and `attempt to call`/`attempt to index` errors name the offending
  callee/target (#228).
- `Inspect` protocol support for VM values returned across the
  `Lua.eval!/2` boundary via display structs for tables, closures,
  userdata, and native functions (#218).
- Mix tasks: `mix lua.eval`, `mix lua.suite`, `mix lua.bench` (#220).
- Lua 5.3 official test suite integration with per-file rationale for
  suite files that are deferred as intentional non-goals (`main.lua`,
  `files.lua`, `attrib.lua`, `verybig.lua` — shell-out, file I/O, and
  filesystem `require` semantics that conflict with a sandboxed embedded
  VM) (#216).
- Benchmark harness comparing against Luerl and PUC-Lua, with quick mode
  and multi-`n` inputs (#230) and a `setup_luaport.sh` helper (#225).

### Changed
- **VM backend**: Luerl is no longer a runtime dependency. The library now
  runs on its own Elixir-native VM. Luerl is kept only as a `:benchmark`-env
  dependency for performance comparison.
- Encoded value tags now use the new VM's internal representation:
  `{:tref, integer()}` for tables (replacing `:luerl.tref()`), `{:udref,
  integer()}` for userdata (replacing `:luerl.usdref()`), `{:native_func,
  fun}` for Elixir-defined Lua callables (replacing `:luerl.erl_func()`),
  and `{:lua_closure, _, _}` for compiled Lua functions.
- Parser error messages have a new format. The old Luerl-style
  `"Line 1: syntax error before: ';'"` is now produced by the new parser
  (e.g. `"Expected expression"`); user-visible string contents differ.
- Chunks no longer require a separate "load" step — `Lua.Chunk` now holds a
  compiled prototype and is reusable across `Lua.eval!/2` calls.
- 64-bit integer arithmetic and bitwise ops wrap on overflow per Lua 5.3
  §3.4.1, instead of widening to bignums (Luerl's behaviour).
- `Lua.RuntimeException` and `Lua.CompilerException` are now publicly
  documented; user code can pattern-match and rescue them.

### Removed
- The `{module(), atom(), list()}` MFA encoding form is no longer accepted
  by `Lua.encode!/2`. Use a function literal or a `deflua` callback
  instead.

### Performance
- Right-size register tuple allocations (#153).
- O(N²) → O(N) upvalue collection in the closure handler (#154).
- O(1) upvalue access by storing upvalues as a tuple (#155).
- Fully tail-recursive CPS executor with line tracking moved off the heap
  (#156).
- Fast-path the executor dispatch loop (#223).
- Fast-path `Numeric.to_signed_int64` for in-range integers (#227).

### Fixed
- 64-bit integer overflow wrapping for arithmetic and bitwise ops (#177).
- Empty/missing-key table reads now return `nil` per Lua 5.3 §3.4.11
  (#179, #200).
- Long-string `[[ ... ]]` lexer handles embedded `]` and bracket levels
  like `[==[ ... ]==]`, including `main.lua`-style headers (#180).
- Comment tokens no longer leak past the lexer in expression lists (#182).
- Stdlib modules are pre-populated in `package.loaded` so `require"io"`
  resolves (#184); module sentinel is set before executing required
  modules (#191).
- For-loop variable now binds per statement, fixing register reuse (#195).
- Closure-handler crash on missing upvalue cells in `get_open_upvalue` and
  `set_open_upvalue` (#196).
- `_ENV` semantics for global variable access (#197).
- Hex literal and string coercion in bitwise ops (#198); `math.fmod`
  implemented for `bitwise.lua` verification (#199).
- Function declaration assigned to in-scope local rather than shadowing
  it (#185).
- Multi-return expansion no longer overflows the register tuple (#189).
- Pattern engine threads VM state through `gsub` callbacks and preserves
  capture order (#188, #190).
- Atom values encode to strings (#158).
- Files containing only comments load successfully.
- Unicode characters supported in Lua scripts.
- `pairs` survives mid-iteration deletion by tracking dead keys (#202).
- Metamethod closures receive operands through varargs (#203).
- Float division by zero yields ±`math.huge` instead of raising (#204);
  `//` and `%` with a float-zero divisor return `inf`/`nan` (#211).
- Lexer treats vertical tab and form feed as whitespace (#206).
- Table-library functions (`insert`, `remove`, `concat`, etc.) honor
  `__index`, `__newindex`, and `__len` (#208).
- Numeric `for` coerces string control values per Lua 5.3 §3.3.5 (#209).
- `io` is now exposed as a table of sandboxed stubs (#210).
- `~=` routes through the `__eq` metamethod (#212); `<=`/`>=` fall back
  through `__lt` per Lua 5.3 §3.4.4 (#213).
- Parser threads position info through bare-expression and
  unexpected-end errors (#222).
- Internal Lua VM frames pruned from `Lua.RuntimeException` stacks by
  default; opt back in with `Lua.new(debug: true)` (#221).
- Line number attribution for the first line of a chunk (#240).
- `string.pack` no longer emits compile warnings (#224).

## [0.4.0] - 2025-12-06

### Changed
- Upgrade to Luerl 1.5.1

### Fixed
- Warnings on Elixir 1.19

## [0.3.0] - 2025-06-09

### Added
- Guards for encoded Lua values in `deflua` functions
  - `is_table/1`
  - `is_userdata/1`
  - `is_lua_func/1`
  - `is_erl_func/1`
  - `is_mfa/1`

### Fixed
- `deflua` function can now specify guards when using or not using state

## [0.2.1] - 2025-05-14

### Added
- `Lua.encode_list!/2` and `Lua.decode_list!/2` for encoding and decoding function arguments and return values

### Fixed
- Ensure that list return values are properly encoded

## [0.2.0] - 2025-05-14

### Changed
- Any data returned from a `deflua` function, or a function set by `Lua.set!/3` is now validated. If the data is not an identity value, or an encoded value, it will raise an exception. In the past, `Lua` and Luerl would happily accept bad values, causing downstream problems in the program. This led to unexpected behavior, where depending on if the data passed was decoded or not, the program would succeed or fail.


## [0.1.1] - 2025-05-13

### Added
- `Lua.put_private/3`, `Lua.get_private/2`, `Lua.get_private!/2`, and `Lua.delete_private/2` for working with private state

## [0.1.0] - 2025-05-12

### Fixed

- Errors now correctly propagate state updates
- Fixed version requirements issues, causing references to undefined `luerl_new`
- Allow Unicode characters to be used in Lua scripts
- Files with only comments can be loaded

### Changed

- Upgrade to Luerl 1.4.1
- Tables must now be explicitly decoded when receiving as arguments `deflua` and other Elixir callbacks

[1.3.0]: https://github.com/deviceio/lua/compare/v1.2.0...v1.3.0
[1.2.0]: https://github.com/deviceio/lua/compare/v1.1.0...v1.2.0
[1.1.0]: https://github.com/deviceio/lua/compare/v1.0.2...v1.1.0
[1.0.2]: https://github.com/deviceio/lua/compare/v1.0.1...v1.0.2
[1.0.1]: https://github.com/deviceio/lua/compare/v1.0.0...v1.0.1
[1.0.0]: https://github.com/deviceio/lua/compare/v0.4.0...v1.0.0
[1.0.0-rc.3]: https://github.com/deviceio/lua/compare/v1.0.0-rc.2...v1.0.0-rc.3
[1.0.0-rc.2]: https://github.com/deviceio/lua/compare/v1.0.0-rc.1...v1.0.0-rc.2
[1.0.0-rc.1]: https://github.com/deviceio/lua/compare/v1.0.0-rc.0...v1.0.0-rc.1
[1.0.0-rc.0]: https://github.com/deviceio/lua/compare/v0.4.0...v1.0.0-rc.0
[0.4.0]: https://github.com/deviceio/lua/compare/v0.3.0...v0.4.0
[0.3.0]: https://github.com/deviceio/lua/compare/v0.2.1...v0.3.0
[0.2.1]: https://github.com/deviceio/lua/compare/v0.2.0...v0.2.1
[0.2.0]: https://github.com/deviceio/lua/compare/v0.1.1...v0.2.0
[0.1.1]: https://github.com/deviceio/lua/compare/v0.1.0...v0.1.1
[0.1.0]: https://github.com/deviceio/lua/compare/v0.0.22...v0.1.0
