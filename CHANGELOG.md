# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

> Upgrading from a Luerl-based `0.x` release? See
> [Upgrading from 0.x](#upgrading-from-0x-luerl-based-versions) below, or the
> full [Migrating to 1.0](guides/migrating-to-1.0.md) guide for step-by-step
> before/after code.

## Upgrading from 0.x (Luerl-based versions)

`1.0.0` replaces the Luerl backend with an Elixir-native Lua 5.3 VM, and
Luerl is no longer a runtime dependency. Most code built on the high-level
`Lua` API (`Lua.new/1`, `Lua.eval!/2`, `Lua.set!/3`, `deflua`,
`Lua.load_api/2`) keeps working unchanged. The breaking changes are all at
the value-encoding and error boundaries:

- **Encoded table / userdata / function tags changed.** Values that carried
  Luerl's internal tags now use the new VM's representation: tables are
  `{:tref, integer()}` (was `:luerl.tref()`), userdata is
  `{:udref, integer()}` (was `:luerl.usdref()`), and Elixir-defined Lua
  callables are `{:native_func, fun}` (was `:luerl.erl_func()`); compiled Lua
  functions are `{:lua_closure, _, _}`. If you pattern-matched the old
  tuples, update the patterns — better still, treat encoded refs as opaque
  and round-trip them through `Lua.decode!/2`.
- **MFA callback encoding was removed.** `Lua.encode!/2` no longer accepts the
  `{module(), atom(), list()}` MFA tuple form. Replace it with a function
  literal or a `deflua` callback.
- **Parser error messages have a new format.** The Luerl-style
  `"Line 1: syntax error before: ';'"` is gone; the native parser produces
  messages like `"Expected expression"`, with rich structured data available
  via `Lua.Parser.parse_structured/1`. Assertions that string-matched the old
  wording need updating.
- **64-bit integers wrap on overflow.** Arithmetic and bitwise ops follow Lua
  5.3 §3.4.1 (wrap-around at 2^63) instead of widening to bignums as Luerl
  did. Code depending on arbitrary-precision integer results will now see
  wrapped values.
- **Chunks are self-contained.** `Lua.Chunk` now holds a compiled prototype
  and is reusable across `Lua.eval!/2` calls; there is no separate load step.
- **Exceptions are public.** `Lua.RuntimeException` and `Lua.CompilerException`
  are documented, so user code can rescue and pattern-match them.

Everything else — the default sandbox, `_G`/`_ENV` semantics, metatables, and
the standard-library surface — is compatible. The full breaking-change list
is in the [`1.0.0-rc.0`](#100-rc0---2026-05-26) entry below.

## [1.2.0] - 2026-12-28

**Lua states can now give memory back.** Until now a state kept every table a script ever created, even
when nothing used it any more. If your state lives for a long time, such as a server process with one Lua
state per customer, a user session or a game world, it could only grow. Now you can turn on a garbage
collector:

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

The collector is generational: it makes frequent small passes over what is new, and a full pass over
everything when the state has grown enough. It works between your calls and also during a long script.
You can collect by hand with `Lua.gc/2`, and watch each pass through `:telemetry` events. It is off
unless you ask for it, and there is a rule to know first if your Elixir code holds on to Lua tables or
functions: see "Garbage collection" under [Added](#added). (#511, #575)

Also new, each with its own entry under [Added](#added):

- **Weak tables.** With the collector on, a script can keep a cache that does not hold on to its
  contents. Once nothing else uses a key, a full pass removes its entry. (#582)

  ```lua
  local cache = setmetatable({}, { __mode = "k" })
  ```

- **`Lua.Sandbox`.** Choose what a script can call, by name or with ready-made sets. (#534)

  ```elixir
  Lua.new(sandbox: Lua.Sandbox.allow("os.getenv"))              # the safe default, and one more
  Lua.new(sandbox: Lua.Sandbox.only([:base, :string, :table]))  # nothing but these
  ```

- **`Lua.Encoder` and `Lua.decode!/3`.** Pass a struct to a script, showing only the fields you name, and
  turn a table back into a struct, a map or a list. (#549, #570)

  ```elixir
  Lua.decode!(lua, ref, into: User)    # a %User{} struct
  Lua.decode!(lua, ref, into: :map)    # %{"id" => 1, "name" => "Ada"}
  ```

- **`Lua.set_deadline/2`.** Give a script a time limit. (#520)

  ```elixir
  Lua.new() |> Lua.set_deadline(100) |> Lua.eval!("while true do end")
  # after 100 ms, raises "deadline exceeded"
  ```

Some slow spots are gone. Adding and removing 2,000 items on a table used as a stack takes 98% less
time: 1.2 ms, down from 66. Finding text at the far end of a long string takes 87% less, and `Lua.new/1`
takes 46% less. A few things are slightly slower. [Performance](#performance) lists both. (#586, #588)

**Before you upgrade, read [Upgrading from 1.1.0](#upgrading-from-1-1-0).** This release fixes a
[security problem in `require`](#security), which matters if you turned `require` on for scripts
you do not trust. Numbers, patterns and argument checks now follow Lua 5.3 more closely, so scripts and
Elixir code that worked on 1.1.0 can raise, or give a different answer.

In this file, *host* means your Elixir code, and *instructions* are the steps counted by the
`:max_instructions` option of `Lua.new/1`.

### Upgrading from 1.1.0

Check these first:

- **You let scripts call `require`.** It now reads only from the paths you set.
  See [what scripts can reach](#changed-breaking-what-scripts-can-reach).
- **You set `:max_instructions`.** Building strings, `load` and `require` cost more, so you may need a
  higher number. See [budget and limits](#changed-breaking-budget-and-limits).
- **Your Elixir code does arithmetic on numbers from a script.** Infinity and NaN now arrive as the
  atoms `:inf`, `:neg_inf` and `:nan`. See [numbers](#changed-breaking-numbers).
- **You store or compare numbers a script turned into text.** `0.1 + 0.2` now prints as `0.3`.
  See [numbers](#changed-breaking-numbers).
- **You match on `[nil]` for a script that returns nothing.** A bare `return` now gives `[]`.
  See [running scripts](#changed-breaking-running-scripts).
- **Your Elixir functions return atoms, or you pass maps, structs or tuples to `Lua.call_function/3`.**
  These values are now converted. See [values between Elixir and
  Lua](#changed-breaking-values-between-elixir-and-lua).
- **Your scripts use the `debug` library.** Most of it is now blocked by default.
  See [what scripts can reach](#changed-breaking-what-scripts-can-reach).

This release adds the library's first runtime dependency, `:telemetry`. It is used to report what the
garbage collector does. (#511)

### Security

#### A script could read files through `require`

This affects 1.0.0 and 1.1.0, only if you enabled `require`, which is off by default. A script could
change `package.path`, a variable that says where modules are, and then load any file your Elixir
process can read. A Lua file ran. For any other file, the error message quoted some of its lines.

`require` now reads only files that match a path the host gave to `Lua.set_lua_paths/2`. A script
cannot change those paths, and a module name cannot lead out of them. If you enable `require` and run
scripts you do not trust, upgrade. (#526)

### Changed (breaking): what scripts can reach

#### `require` needs a path from the host

`require` used to look in the working directory when no path was set. Now it finds no files until you
set one. Assigning `package.path` or `package.cpath` is still accepted, from a script or with
`Lua.set!/3`, but no longer changes where `require` looks.

```elixir
# 1.1.0: finds ./settings.lua
# 1.2.0: raises "module 'settings' not found"
Lua.new(exclude: [[:require], [:package]])
|> Lua.eval!("return require('settings')")

# 1.2.0: finds priv/lua/settings.lua
Lua.new(sandbox: Lua.Sandbox.require_from("priv/lua"))
|> Lua.eval!("return require('settings')")
```

Name a module in a subdirectory with a dot. `require("sub/x")` used to work and is now refused, so
write `require("sub.x")`. (#526)

#### Most `debug` functions are blocked by default

Only `debug.traceback` and `debug.getinfo` still work in the default sandbox. The other functions let a
script read and replace what your Elixir functions hold, and change tables that you locked against
scripts. They now raise, for example `debug.getmetatable(_) is sandboxed`.

If your scripts need one, or use a library that does (luassert uses `debug.getmetatable`), allow it by
name:

```elixir
Lua.new(sandbox: Lua.Sandbox.allow(["debug.getmetatable", "debug.setmetatable"]))
```

If you pass your own `:sandboxed` list, nothing changes: these functions stay open unless you add them
to it. (#527)

### Changed (breaking): budget and limits

Each of these can stop a script that ran on 1.1.0. If you trust the script, raise or remove the limit:

```elixir
Lua.new(
  max_instructions: 50_000_000,
  max_nesting_depth: :infinity,
  max_shared_function_words: :infinity,
  max_function_terms: :infinity
)
```

#### More work counts against `:max_instructions`

This only matters if you set `:max_instructions`. Some slow operations used to cost almost nothing, so
a script could do much more work than its budget allowed. They now cost about as much as they take:

| Work | What it costs now |
| --- | --- |
| Building a string | 1 instruction for each 16 bytes. A `..` result under 64 bytes is free (#581) |
| `load` and `require` | 4 instructions for each byte of source. `load` cost 1 for each 16 bytes, `require` nothing (#574) |
| Reading or writing a table that falls back to another table (`__index`, `__newindex`), many deep | grows with the depth (#521) |
| `debug.traceback` in deep recursion | grows with the depth (#521) |
| `string.gsub` | also grows with the length of the replacement string, for each match (#507) |
| A pattern call that ends in an error | the work done before the error (#507) |
| Passing an Elixir function to Lua while a script runs | grows with the data the function holds (#529) |

Appending to a string in a loop is the case most likely to surprise you, because every step copies the
whole string:

```lua
local s = ""
for i = 1, 1000 do s = s .. "0123456789" end
-- 1.1.0: about 1,000 instructions
-- 1.2.0: about 314,000 instructions
```

Collect the pieces in a table and join them once with `table.concat`. That costs about 1,700
instructions, the same as before. The [guide to untrusted
scripts](guides/untrusted-scripts.md#building-strings) has more on this.

#### Deeply nested source is refused

Source nested more than 200 levels deep now fails to compile with `too many C levels (limit is 200)`.
Each open parenthesis, block, table or function counts, and so does each value in one long `..` chain.
Some count twice: functions inside functions stop at about 100. This is the limit of standard Lua, and
scripts written by hand do not come near it. Generated ones can. Change it with `:max_nesting_depth`.
(#563, #574)

#### Elixir functions that hold very large data are refused

`Lua.set!/3` and `Lua.encode!/2` now raise `Lua.RuntimeException` for an Elixir function that holds
other functions that a script passed in, many times over. While a script runs, they also raise for one
that holds too much data of any kind. A script could use such a function to stall the VM outside its
budget. If this affects you, keep the data outside the function, for example in its own process, or
raise the limit: `:max_shared_function_words` (default 1,000,000 words of memory, 8 MB) or
`:max_function_terms` (default 4,000,000 values). (#519, #529)

### Changed (breaking): numbers

#### Infinity and NaN are now real values

Elixir has no float for infinity or for NaN ("not a number", the result of `0/0`). On 1.1.0, the
library used the largest float instead, or raised. Now the host sees three atoms:

```elixir
Lua.eval!("return 1/0, -1/0, math.huge")
# 1.1.0: {[1.0e308, -1.0e308, 1.0e308], lua}
# 1.2.0: {[:inf, :neg_inf, :inf], lua}

Lua.eval!("return 1e308 * 10, math.sqrt(-1)")
# 1.1.0: raises
# 1.2.0: {[:inf, :nan], lua}
```

In your Elixir code, handle the atoms before you compare or calculate. `is_number(:inf)` is `false`, and
Elixir sorts atoms after numbers, so `:neg_inf > 100` is `true`:

```elixir
case value do
  :inf -> limit
  :neg_inf -> 0
  :nan -> 0
  number -> number |> max(0) |> min(limit)
end
```

The same atoms are numbers on the way in. `Lua.encode!(lua, :inf)` used to give the string `"inf"`, so
pass a string if you mean the word. This holds for map keys, and for paths such as
`Lua.set!(lua, [:config, :inf], 1)`. NaN cannot be a table key, so writing to a `:nan` key raises
`table index is NaN`.

In scripts:

- `math.sqrt(-1)`, `math.log(0)`, `math.fmod(1, 0.0)` and similar calls return NaN or infinity where
  they raised. A script that caught the error with `pcall` must test the result: only NaN is not equal
  to itself (`x ~= x`).
- A calculation that is too large, such as `1e308 * 10`, gives infinity where it raised.
- `tostring(1/0)` is `inf`, not `1.0e308`.
- Infinity does not convert to an integer. `string.format("%d", math.huge)` now raises
  `number has no integer representation`. So do `%x`, `%o`, `os.difftime`, `utf8.offset` and the start
  position of `string.find`. (#532)

#### Floats are written the way standard Lua writes them

A float turned into text now has at most 14 significant digits. The number itself does not change, but
text you store or compare can:

| Expression | 1.1.0 | 1.2.0 |
| --- | --- | --- |
| `tostring(0.1 + 0.2)` | `0.30000000000000004` | `0.3` |
| `tostring(1 / 3)` | `0.3333333333333333` | `0.33333333333333` |
| `tostring(1e14)` | `100000000000000.0` | `1e+14` |
| `tostring(1e100)` | `1.0e100` | `1e+100` |
| `tostring(1.5e-7)` | `1.5e-7` | `1.5e-07` |

This applies to `print`, `..` and `table.concat` too. To keep every digit, use
`string.format("%.17g", x)`.

`string.format` had two related errors. `%g` rounded some numbers wrongly (`1000005.0` gave
`1.00001e+06` and now gives `1e+06`), and the `#` flag was ignored with `%g` and `%.0f`. (#558, #564)

### Changed (breaking): values between Elixir and Lua

#### What your Elixir functions can return

Functions defined with `deflua` or set with `Lua.set!/3` can now return maps, lists of maps, functions,
and structs that have a `Lua.Encoder` (see Added, below). These raised on 1.1.0:

```elixir
lua = Lua.set!(Lua.new(), [:user], fn _ -> %{name: "Ada"} end)
Lua.eval!(lua, "return user().name")
# 1.1.0: raises
# 1.2.0: {["Ada"], lua}
```

**Atoms no longer raise.** An atom becomes a string, except `true`, `false`, `nil` and the three number
atoms above. A function that returns `:error` by mistake used to fail loudly. The script now gets the
string `"error"`, which counts as true. To report an error, return `{:error, reason}` or raise.

These still raise: tuples other than the ones the documentation lists, structs without a `Lua.Encoder`,
and the lists of `{key, value}` pairs that `Lua.decode!/2` returns for a table. (#497, #549)

#### Error reasons and arguments are converted

The `reason` in `{:error, reason}` and the arguments you give `Lua.call_function/3` and
`Lua.call_function!/3` are now converted like any other value. On 1.1.0 a script received atoms, maps
and structs there as opaque values it could not read.

```elixir
{:ok, [f], lua} = Lua.call_function(lua, [:make_handler], [])
Lua.call_function(lua, f, [%{id: 1}])
# 1.1.0: type(arg) is "userdata"
# 1.2.0: type(arg) is "table", and arg.id is 1
```

Tuples, process ids and lists of `{key, value}` pairs are now refused as arguments. To hand a script a
value it should only hold and pass back, wrap it: `{:userdata, term}`. (#549)

#### Map keys must be strings, numbers, booleans or atoms

Any other key in a map you give to Lua, such as a tuple or a struct, now raises. It used to be kept, and
a script could print every field of a struct used as a key. (#549)

#### Structs without an encoder raise a new error

The message now names the struct and says how to fix it. When `Lua.encode!/2` or a function's return
value is refused, the exception's `:original` field is an `%ArgumentError{}`, where it was a string or a
keyword list. A script's `pcall` around such a call sees `error in host function`. (#497, #549)

#### `Lua.Table.deep_cast/1` returns a list only for a sequence

A sequence is a table whose keys are exactly 1 to n. Other tables could come back as lists with keys
missing, and a long sequence came back as a map:

| Table | 1.1.0 | 1.2.0 |
| --- | --- | --- |
| `{1, 2, x = 3}` | `[1, 2, 3]` | `%{1 => 1, 2 => 2, "x" => 3}` |
| `{[1] = 1, [5] = 3}` | `[1, 3]` | `%{1 => 1, 5 => 3}` |
| 40 items in order | a map | a list |

`Lua.Table.as_list/1` now returns a sequence in order at any length. `Lua.Table.as_string/2` writes every
key, where it could drop some, and orders them. (#568)

#### Error text you may match on

| When | 1.1.0 | 1.2.0 |
| --- | --- | --- |
| A `deflua` function loaded with `Lua.load_api(lua, Mod, scope: "other")` fails | `docs.two() failed` | `other.two() failed`, the name the script called (#579) |
| `table.sort` cannot compare two tables | `bad argument to 'table.sort' (attempt to compare table with table)` | `attempt to compare table with table` (#576) |
| `string.gsub` with a bad capture in the replacement | `invalid capture index %2 in replacement string` | `invalid capture index %2` (#497) |
| `require` finds nothing | `module 'x' not found` | the same, then one line for each place it looked (#559) |
| A library function is called with an argument missing | `bad argument #1 to 'math.floor' (value expected)` | `bad argument #1 to 'math.floor' (number expected, got no value)` (#564) |
| `string.format` or `string.pack` gets the wrong type | `bad argument to 'string.format' (number expected)` | `bad argument #2 to 'string.format' (number expected, got string)` (#564) |

### Changed (breaking): running scripts

#### A bare `return` returns nothing

`return` with no value gave one `nil`. Now it gives no values, as in standard Lua:

```elixir
Lua.eval!("return")
# 1.1.0: {[nil], lua}
# 1.2.0: {[], lua}
```

`Lua.call_function/3` changes in the same way, so check for matches on `{:ok, [nil], lua}`. In a script,
`local x = f()` still sets `x` to `nil`, but code that counts results sees a difference:
`select("#", f())` is `0`, and `type(f())` raises `bad argument #1 to 'type' (value expected)`. (#566)

#### Malformed patterns raise

`string.find`, `match`, `gmatch` and `gsub` often answered "no match" for a pattern that is not valid:

```lua
string.find("a", "a%")
-- 1.1.0: nil
-- 1.2.0: raises "malformed pattern (ends with '%')"
```

If a pattern comes from a user, call these functions through `pcall`. As in standard Lua, the error
comes only when matching reaches the bad part. So `string.find("a", "b[")`, which raised, now returns
`nil`, and `string.gmatch` raises on the first step of the loop, not when you call it. (#504)

#### Wrong arguments raise

Some library functions ignored an argument they could not use. They now raise an error that names the
argument:

| Call | Raises when |
| --- | --- |
| `string.find`, `string.match`, `string.gsub`, `string.unpack` | the position or count is not a whole number |
| `string.format` with `%d`, `%i`, `%x`, `%X` or `%o` | the number is not whole, such as `1.5` |
| `os.date`, `os.difftime`, `os.setlocale` | an argument has the wrong type, or the locale category is unknown |
| `load` | the chunk is not a string or function (it returned `nil` and a message), or the name or mode is not text or a number |
| `collectgarbage` | the option is unknown |
| `error`, `debug.traceback`, `debug.getinfo`, `debug.getupvalue` | the level or index is not a whole number |
| `debug.setmetatable` | the metatable is not a table or `nil` (it removed the metatable) |

Other calls that raised now work, because Lua converts between numbers and text:
`string.len(123)` is `3` and `math.floor("3.7")` is `3`. `debug.getinfo` with a level that does not
exist now returns `nil`. (#525, #564)

#### Source that no longer compiles

- `break` outside a loop, even in code that never runs. (#566)
- `goto` to a label that is not visible from it, such as one in a separate block, and a jump past
  a `local` line into code that can use that variable. 1.1.0 missed some of these, and missed a label
  used twice, inside a function. (#563)
- `a # b`, which is not Lua. (#508)

#### Metamethods

- `__unm`, `__len` and `__bnot` functions are called with the same value as both arguments, as in
  standard Lua. An Elixir function used as one now gets a list of two arguments. (#554)
- A `__concat` in the metatable that all strings share no longer runs for `1 .. "a"` inside a function.
  At the top level of a script it never did. (#548)
- A table given to `string.gsub` as the replacement is read through its `__index`, which was
  ignored. (#507)

#### How `require` loads a module

These follow standard Lua, and matter if your modules manage `package` themselves:

- `require` tries the functions in `package.searchers` in order. A script that replaces the whole
  `package` table must include one.
- A value in `package.preload` must be a function.
- While a module loads, `package.loaded[name]` is `nil`. It was `true`. A module that requires itself
  still gets `true`.
- A module that ends in a bare `return` runs once. It ran again on each `require`.
- A module that sets its own `package.loaded[name]` and returns nothing keeps that value.
- If loading failed, the next `require` tries again. It returned `true`. (#518, #559, #566)

#### Weak tables drop entries

A weak table is one whose metatable has a `__mode` field, which says that the table should not keep its
keys or values alive. 1.1.0 ignored the field. Now a full garbage collection removes entries that
nothing else uses. This only affects you if you turn on garbage collection or call `Lua.gc/2`. There is
an example under Added, below. (#582)

#### Function names in text

`tostring(print)` is `function: 0x...`, where it was `function: builtin: 0x...`. The address shown for an
Elixir function is different too, and two large ones can show the same address. Compare functions with
`==`, not by their text. (#529, #559)

### Changed: compiled scripts you saved

`Lua.load_chunk!/2` compiles a script once so that you can run it many times. If you save the compiled
script, for example in a file or a database, or send it to another machine, note that what is inside it
changed in this release:

- **Compiled by 1.1.0, run on 1.2.0:** works, with the same results. You do not need to compile it again.
  Each run converts it first, which took 1 to 6 microseconds for the scripts we tried.
- **Compiled by 1.2.0, run on 1.1.0:** do not do this. The scripts we tried gave the right results, but
  some errors came out wrong:

```lua
local function f() undefinedfn() end
f()
-- on 1.2.0: attempt to call a nil value (global 'undefinedfn')
-- on 1.1.0: no function clause matching in Lua.VM.Executor.format_target_hint/1
```

This matters if you might go back to 1.1.0, or if some of your machines still run it. Keep the source of
each script, so that you can compile it again. (#586)

### Added

#### Garbage collection

A state keeps every table a script creates, even the ones the script no longer uses. If you keep one
state and call it many times, it grows. Now it can free what is no longer in use:

```elixir
lua = Lua.new(gc: :auto)
{_, lua} = Lua.eval!(lua, "for i = 1, 200000 do local t = {i} end")
map_size(lua.state.tables)
# without gc: :auto, more than 200,000 tables
# with gc: :auto, a few hundred
```

It is off by default. When on, it collects between your calls and also while a script runs, so one long
loop does not grow without end. You can also collect when you choose, on any state, with `Lua.gc/2`:
`lua = Lua.gc(lua, mode: :major)`.

**Before you turn it on, check which tables and functions your Elixir code holds.** A reference such as
`{:tref, 12}`, which you get with `decode: false`, stays good while you make one more call into Lua, and
until that call returns. After that it can be freed unless Lua can still reach it. To keep one, store it
in a global with `Lua.set!/3` or in private storage with `Lua.put_private/3`. Using a freed one raises
an error in most cases, but not in all.

Two more rules. Use a reference only with the state it came from or a later one: with an older state it
can read as a different value, without an error. And an Elixir function that a script calls must return
the state it was given, or one made from it. The documentation of `Lua.gc/2` has the full rules.

What else to know:

- Collecting takes time that depends on how much is in use. In one measurement, with 300,000
  functions in use, a call that collected took 20 ms instead of 0.15 ms. To collect less often, raise
  `:gc_minor_after` (default 1,000) and `:gc_major_pause` (default 200).
- Collecting needs spare memory while it runs. In another measurement, a state of 35 MB needed a process
  heap limit of about 232 MB with collection on, and 150 MB without.
- With collection on, every call into Lua also pays a small check, about 30 to 40 ns.
- `:max_instructions` does not count this time, and nothing limits how long one collection takes.
- It frees only what a script can no longer reach. A script that keeps adding new keys to a global table
  still grows, even if it deletes the old ones.
- In a script, `collectgarbage()` now collects, and `collectgarbage("count")` gives an estimate of memory
  in use. A script cannot turn the collector off. Without `gc: :auto`, `collectgarbage`
  still frees nothing, and `"count"` gives 0.
- `__gc` functions never run.
- Each collection sends the `:telemetry` events `[:lua, :gc, :start]` and `[:lua, :gc, :stop]`, or
  `[:lua, :gc, :exception]`, with times and counts and no script data. (#511, #575)

#### Weak tables

With garbage collection, a script can keep a cache that does not hold on to its contents:

```lua
local cache = setmetatable({}, { __mode = "k" })
local user = {}
cache[user] = "Ada"
user = nil
collectgarbage()
-- gc: :auto    the entry is gone
-- otherwise    the entry stays
```

Only a full collection removes entries: one made by `collectgarbage()`, by `Lua.gc(lua, mode: :major)`,
or by `gc: :auto` when it decides one is due. (#582)

#### `Lua.Sandbox`: choose what scripts can call

Name functions the way a script does. A misspelled name raises and suggests the right one:

```elixir
alias Lua.Sandbox

Lua.new(sandbox: Sandbox.allow("os.getenv"))              # the default, and one more
Lua.new(sandbox: Sandbox.block("string.rep"))             # the default, and one less
Lua.new(sandbox: Sandbox.only([:base, :string, :table]))  # nothing but these
Lua.new(sandbox: Sandbox.require_from("priv/lua"))        # require, from one directory
```

`Lua.Sandbox.of/1` returns the sandbox of a state, and `Lua.Sandbox.allowed?/2` answers whether it allows
a function. (#534)

#### `Lua.Encoder`: structs in scripts

Say which fields of a struct a script can see:

```elixir
defmodule User do
  @derive {Lua.Encoder, only: [:id, :name]}
  defstruct [:id, :name, :password_hash]
end

lua = Lua.set!(Lua.new(), [:user], %User{id: 1, name: "Ada", password_hash: "x"})
Lua.eval!(lua, "return user.name, user.password_hash")
# {["Ada", nil], lua}
```

`Date`, `Time`, `NaiveDateTime` and `DateTime` work without this, and become text such as
`"2026-01-02"`. The limits on table size, string size and instructions do not apply while your encoder
runs. (#549)

#### `Lua.decode!/3`: tables as structs, maps and lists

Name the shape you want with `:into`. `ref` is a table that `Lua.eval!/3` returned with
`decode: false`:

```elixir
Lua.decode!(lua, ref, into: User)    # %User{id: 1, name: "Ada"}
Lua.decode!(lua, ref, into: [User])  # a list of them
Lua.decode!(lua, ref, into: :map)    # %{"id" => 1, "name" => "Ada"}
Lua.decode!(lua, ref, into: :list)   # for {1, 2, 3}: [1, 2, 3]
```

A script can set only the fields named in the struct's `@derive`. Name them in the call for a struct
without one: `into: {User, only: [:id, :name]}`. To check the values, define `from_lua/1` in your module
(see `Lua.Decoder`). (#570)

#### `Lua.set_deadline/2`: a time limit

```elixir
Lua.new() |> Lua.set_deadline(100) |> Lua.eval!("while true do end")
# after 100 ms, raises "deadline exceeded"
```

Set it before each call: a deadline that has passed stays passed, so every later call on that state
raises too. A script can catch the error with `pcall`, but the next loop step or function call raises it
again. `Lua.deadline/1` returns the time left.

The limit is not exact. Lua checks the clock at loops and calls, so one long operation, such as a very
large table written out in the source, can run well past it. To stop untrusted code for certain, run it
in a process you can kill. (#520)

#### Also new

- `Lua.new(max_source_bytes: 100_000)` refuses longer source. It is off by default. (#574)
- `package.searchers`, a list of functions that a script can extend to load modules from anywhere, and
  `package.config`. (#559)
- `config :lua, check_reloads: false`, set when you compile, skips a check that `Lua.new/1` makes in
  development. (#562)
- Guides to [running untrusted scripts](guides/untrusted-scripts.md) and to
  [`require` and third-party libraries](guides/require-and-libraries.md). (#546, #571)
- If you copied the `SafeLua` recipe from the sandboxing guide, copy it again. The old one killed the
  process that called it when a script ran out of time. (#534)

### Deprecated

- The `:sandboxed` and `:exclude` options of `Lua.new/1`, in favor of `:sandbox`. They keep working in
  every 1.x release, without a warning, and are to be removed in 2.0. They cannot be combined with
  `:sandbox`. `Lua.new/1` has a table of old and new forms. (#534)

### Performance

Most scripts run at about the same speed as on 1.1.0. We measured each case below on one machine, with
1.1.0 and then this release.

Faster:

- **Using a table as a stack**, with `t[#t + 1] = x` to add and `t[#t] = nil` to remove. 1.1.0 looked
  through the whole table after each removal, so a long stack was very slow. Adding and removing 2,000
  items went from about 66 ms to 1.2 ms. Setting an item to a new value and then reading `#t` had the
  same problem: doing that 2,000 times went from about 44 ms to 1 ms. (#586)
- **Finding text far into a long string.** `string.find` with a pattern that matches only at the end of
  the string took 62 microseconds and now takes 8. Loops with `string.gmatch` and `string.gsub` take
  about 5 to 18% less time. (#586, #593)
- **Creating a state.** `Lua.new/1` takes 0.3 microseconds, down from 0.5. With the old `:exclude` option
  it takes 1.3, down from 6.8. (#583, #588)
- **Function calls.** A script that does little but call functions takes about 7% less time. (#583, #586)
- **Decoding a list of tables** takes about 20 to 35% less time. (#528, #590)
- **Compiling very large scripts.** A generated script with 16,000 small functions took about 15 seconds
  and now takes 0.2. (#539)

Slower:

- **Appending to a string in a loop**, `s = s .. "0123456789"`, takes up to about 6% longer. Part of this
  is the new charge for building strings. We have not found the cause of the rest. (#581)
- **Creating closures** (functions made inside other functions) and **calling methods on objects**, as in
  `v:scaled(2):len2()`, take up to about 5% longer in most of our runs. We have not found the cause.

### Fixed

#### Wrong results

- `%` with floats could give a wrong remainder: `1e16 % 3.0` was `0.0` and is now `1.0`. A zero result
  keeps the sign of the first number. (#545)
- `goto` could jump to the wrong label when an outer block used the same name later on. (#563)
- `__eq`, `__lt` and `__le` functions that return something other than `true` or `false` now give a
  boolean, as in standard Lua. `~=` raised with such an `__eq`. (#576)
- `table.sort` uses `__lt` when you give no comparison function. It raised. (#576)
- A function called with `Lua.call_function/3` could see an empty `...` if it used `and` or `or`. (#554)
- `rawequal(1, 1.0)` is `true`, and NaN is a number everywhere: `string.format("%s", 0/0)` gave
  `table`. (#517)
- `string.gsub` with a table keeps the text when the value is missing or `false`. It put the first
  capture there. It also accepts a number as the replacement. (#507)
- The pattern `%f[set]`, which matches at the edge of a word, works. (#504)
- A set such as `[a-%]]`, and `*`, `+`, `-` or `?` after `%b()` or `%1`, are read as in Lua 5.3. (#504)
- `utf8.offset(s, 0, #s + 1)` returns `#s + 1`. (#517)
- A string used as `__index` works. (#517)

#### Errors and crashes

- When a Lua function that your Elixir code called fails, the changes it made before the error are kept,
  and if it raised a table, your Elixir code can read that table. The cost is that catching such an error
  is a little slower. (#525)
- An Elixir function that re-raises a failed call, and keeps the original error inside the new one, no
  longer refills the script's instruction budget. (#521)
- `tostring` of an Elixir function that holds the same data many times over no longer hangs. (#529)
- `g = 1, 2, ...` no longer raises an internal error, and a misplaced `goto` inside a function no longer
  crashes `load` or `Lua.parse_chunk/1`. (#563, #566)
- A `deflua` function can return a list that starts with a table it was given, such as `[table]`. It was
  refused as a keyword list. (#497)
- The error for a character code that is too large, such as `"\300"`, is always valid UTF-8. (#499)
- A function made in one state and used in another could read or change the other state's variables by
  accident. (#578)
- `os.time` accepts years before -9999 and after 9999 on Elixir 1.16. (#503)

#### Modules loaded with `require`

- A module receives its name and file path as `...`, so scripts can read where the file is on your
  machine. A function in `package.preload` receives the name and `nil`. (#554)

#### Building and printing source

- `Lua.AST.PrettyPrinter` writes source that parses back to the same tree. It lost some parentheses,
  comments and escapes, and wrote `- -x` as a comment. (#499, #508)
- `Lua.AST.Builder` raises `ArgumentError` for a name that Lua cannot spell, such as `"a b"`. (#561)
- The library compiles without warnings on Elixir 1.20. (#530)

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
