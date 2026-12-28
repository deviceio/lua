# Upgrading to 1.2

This guide is for moving from `1.1.0` to `1.2.0`. Most code and most scripts keep working. The parts
that can break yours are listed here by what you do, so find the lines below that describe your code
and skip the rest.

In this guide, *host* means your Elixir code, and *instructions* are the steps counted by the
`:max_instructions` option of `Lua.new/1`.

## Check these first

| If this is you | What changed |
| --- | --- |
| You let scripts call `require` | It reads only from the paths you set. This also fixes a security problem. [Details](#if-you-let-scripts-call-require) |
| Your scripts use the `debug` library | Most of it is blocked by default. [Details](#if-your-scripts-use-the-debug-library) |
| You set `:max_instructions` | Building strings, `load` and `require` cost more. [Details](#if-you-set-max_instructions) |
| You do arithmetic in Elixir on numbers from a script | Infinity and NaN arrive as atoms. [Details](#if-you-calculate-with-numbers-from-a-script) |
| You store or compare numbers a script turned into text | `0.1 + 0.2` prints as `0.3`. [Details](#if-you-store-or-compare-numbers-as-text) |
| Scripts call your Elixir functions | Atoms, maps and structs are converted. [Details](#if-scripts-call-your-elixir-functions) |
| You pass maps, structs or tuples to `Lua.call_function/3` | They are converted, or refused. [Details](#if-you-pass-values-to-lua-call_function-3) |
| You match on what a script returns | A bare `return` gives `[]`, not `[nil]`. [Details](#if-you-match-on-what-a-script-returns) |
| You match on error text | Some messages changed. [Details](#if-you-match-on-error-messages) |
| You save compiled scripts | They cannot go back to 1.1.0. [Details](#if-you-save-compiled-scripts) |

## Bump the dependency

```elixir
# mix.exs
def deps do
  [
    {:lua, "~> 1.2"}
  ]
end
```

This release adds the library's first runtime dependency, `:telemetry`. It is used to report what the
garbage collector does. ([#511](https://github.com/deviceio/lua/pull/511))

## If you let scripts call `require`

### A script could read files it should not

This affects 1.0.0 and 1.1.0, only if you enabled `require`, which is off by default. A script could
change `package.path`, a variable that says where modules are, and then load any file your Elixir
process can read. A Lua file ran. For any other file, the error message quoted some of its lines.

`require` now reads only files that match a path the host gave to `Lua.set_lua_paths/2`. A script
cannot change those paths, and a module name cannot lead out of them. If you enable `require` and run
scripts you do not trust, upgrade. ([#526](https://github.com/deviceio/lua/pull/526))

### Set the paths `require` reads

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
write `require("sub.x")`. ([#526](https://github.com/deviceio/lua/pull/526))

`Lua.Sandbox.require_from/1` and `Lua.set_lua_paths/2` have more on paths.

### How a module is loaded

These follow standard Lua, and matter if your modules manage `package` themselves:

- `require` tries the functions in `package.searchers` in order. A script that replaces the whole
  `package` table must include one.
- A value in `package.preload` must be a function.
- While a module loads, `package.loaded[name]` is `nil`. It was `true`. A module that requires itself
  still gets `true`.
- A module that ends in a bare `return` runs once. It ran again on each `require`.
- A module that sets its own `package.loaded[name]` and returns nothing keeps that value.
- If loading failed, the next `require` tries again. It returned `true`. ([#518](https://github.com/deviceio/lua/pull/518), [#559](https://github.com/deviceio/lua/pull/559), [#566](https://github.com/deviceio/lua/pull/566))

A module also receives its name and file path as `...`, so scripts can read where the file is on your
machine. A function in `package.preload` receives the name and `nil`. ([#554](https://github.com/deviceio/lua/pull/554))

## If your scripts use the `debug` library

Only `debug.traceback` and `debug.getinfo` still work in the default sandbox. The other functions let a
script read and replace what your Elixir functions hold, and change tables that you locked against
scripts. They now raise, for example `debug.getmetatable(_) is sandboxed`.

If your scripts need one, or use a library that does (luassert uses `debug.getmetatable`), allow it by
name:

```elixir
Lua.new(sandbox: Lua.Sandbox.allow(["debug.getmetatable", "debug.setmetatable"]))
```

If you pass your own `:sandboxed` list, nothing changes: these functions stay open unless you add them
to it. ([#527](https://github.com/deviceio/lua/pull/527))

## If you set `:max_instructions`

This only matters if you set `:max_instructions`. Some slow operations used to cost almost nothing, so
a script could do much more work than its budget allowed. They now cost about as much as they take:

| Work | What it costs now |
| --- | --- |
| Building a string | 1 instruction for each 16 bytes. A `..` result under 64 bytes is free ([#581](https://github.com/deviceio/lua/pull/581)) |
| `load` and `require` | 4 instructions for each byte of source. `load` cost 1 for each 16 bytes, `require` nothing ([#574](https://github.com/deviceio/lua/pull/574)) |
| Reading or writing a table that falls back to another table (`__index`, `__newindex`), many deep | grows with the depth ([#521](https://github.com/deviceio/lua/pull/521)) |
| `debug.traceback` in deep recursion | grows with the depth ([#521](https://github.com/deviceio/lua/pull/521)) |
| `string.gsub` | also grows with the length of the replacement string, for each match ([#507](https://github.com/deviceio/lua/pull/507)) |
| A pattern call that ends in an error | the work done before the error ([#507](https://github.com/deviceio/lua/pull/507)) |
| Passing an Elixir function to Lua while a script runs | grows with the data the function holds ([#529](https://github.com/deviceio/lua/pull/529)) |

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
scripts](untrusted-scripts.md#building-strings) has more on this.

## If you run very large or generated scripts

A limit can now stop a script, or an Elixir function, that worked on 1.1.0. If you trust the script,
raise or remove the limit:

```elixir
Lua.new(
  max_nesting_depth: :infinity,
  max_shared_function_words: :infinity,
  max_function_terms: :infinity
)
```

### Deeply nested source is refused

Source nested more than 200 levels deep now fails to compile with `too many C levels (limit is 200)`.
Each open parenthesis, block, table or function counts, and so does each value in one long `..` chain.
Some count twice: functions inside functions stop at about 100. This is the limit of standard Lua, and
scripts written by hand do not come near it. Generated ones can. Change it with `:max_nesting_depth`.
([#563](https://github.com/deviceio/lua/pull/563), [#574](https://github.com/deviceio/lua/pull/574))

### Elixir functions that hold very large data are refused

`Lua.set!/3` and `Lua.encode!/2` now raise `Lua.RuntimeException` for an Elixir function that holds
other functions that a script passed in, many times over. While a script runs, they also raise for one
that holds too much data of any kind. A script could use such a function to stall the VM outside its
budget. If this affects you, keep the data outside the function, for example in its own process, or
raise the limit: `:max_shared_function_words` (default 1,000,000 words of memory, 8 MB) or
`:max_function_terms` (default 4,000,000 values). ([#519](https://github.com/deviceio/lua/pull/519), [#529](https://github.com/deviceio/lua/pull/529))

## If a script no longer compiles

These are errors in standard Lua, and 1.1.0 missed them:

- `break` outside a loop, even in code that never runs. ([#566](https://github.com/deviceio/lua/pull/566))
- `goto` to a label that is not visible from it, such as one in a separate block, and a jump past
  a `local` line into code that can use that variable. 1.1.0 missed some of these, and missed a label
  used twice, inside a function. ([#563](https://github.com/deviceio/lua/pull/563))
- `a # b`, which is not Lua. ([#508](https://github.com/deviceio/lua/pull/508))

A script can also be [nested too deeply](#deeply-nested-source-is-refused).

## If you calculate with numbers from a script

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
  position of `string.find`. ([#532](https://github.com/deviceio/lua/pull/532))

## If you store or compare numbers as text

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
`1.00001e+06` and now gives `1e+06`), and the `#` flag was ignored with `%g` and `%.0f`. ([#558](https://github.com/deviceio/lua/pull/558), [#564](https://github.com/deviceio/lua/pull/564))

## If scripts call your Elixir functions

### What they can return

Functions defined with `deflua` or set with `Lua.set!/3` can now return maps, lists of maps, functions,
and structs that have a `Lua.Encoder`. These raised on 1.1.0:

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
and the lists of `{key, value}` pairs that `Lua.decode!/2` returns for a table. ([#497](https://github.com/deviceio/lua/pull/497), [#549](https://github.com/deviceio/lua/pull/549))

### Error reasons

The `reason` in `{:error, reason}` is now converted like any other value. On 1.1.0 a script received
atoms, maps and structs there as opaque values it could not read. ([#549](https://github.com/deviceio/lua/pull/549))

### Map keys must be strings, numbers, booleans or atoms

Any other key in a map you give to Lua, such as a tuple or a struct, now raises. It used to be kept, and
a script could print every field of a struct used as a key. ([#549](https://github.com/deviceio/lua/pull/549))

### Structs without an encoder raise a new error

The message now names the struct and says how to fix it. When `Lua.encode!/2` or a function's return
value is refused, the exception's `:original` field is an `%ArgumentError{}`, where it was a string or a
keyword list. A script's `pcall` around such a call sees `error in host function`. ([#497](https://github.com/deviceio/lua/pull/497), [#549](https://github.com/deviceio/lua/pull/549))

To say what a script may see of a struct, see `Lua.Encoder`.

## If you pass values to `Lua.call_function/3`

The arguments you give `Lua.call_function/3` and `Lua.call_function!/3` are now converted like any other
value. On 1.1.0 a script received atoms, maps and structs there as opaque values it could not read.

```elixir
{:ok, [f], lua} = Lua.call_function(lua, [:make_handler], [])
Lua.call_function(lua, f, [%{id: 1}])
# 1.1.0: type(arg) is "userdata"
# 1.2.0: type(arg) is "table", and arg.id is 1
```

Tuples, process ids and lists of `{key, value}` pairs are now refused as arguments. To hand a script a
value it should only hold and pass back, wrap it: `{:userdata, term}`. ([#549](https://github.com/deviceio/lua/pull/549))

## If you match on what a script returns

### A bare `return` returns nothing

`return` with no value gave one `nil`. Now it gives no values, as in standard Lua:

```elixir
Lua.eval!("return")
# 1.1.0: {[nil], lua}
# 1.2.0: {[], lua}
```

`Lua.call_function/3` changes in the same way, so check for matches on `{:ok, [nil], lua}`. In a script,
`local x = f()` still sets `x` to `nil`, but code that counts results sees a difference:
`select("#", f())` is `0`, and `type(f())` raises `bad argument #1 to 'type' (value expected)`. ([#566](https://github.com/deviceio/lua/pull/566))

### `Lua.Table.deep_cast/1` returns a list only for a sequence

A sequence is a table whose keys are exactly 1 to n. Other tables could come back as lists with keys
missing, and a long sequence came back as a map:

| Table | 1.1.0 | 1.2.0 |
| --- | --- | --- |
| `{1, 2, x = 3}` | `[1, 2, 3]` | `%{1 => 1, 2 => 2, "x" => 3}` |
| `{[1] = 1, [5] = 3}` | `[1, 3]` | `%{1 => 1, 5 => 3}` |
| 40 items in order | a map | a list |

`Lua.Table.as_list/1` now returns a sequence in order at any length. `Lua.Table.as_string/2` writes every
key, where it could drop some, and orders them. ([#568](https://github.com/deviceio/lua/pull/568))

## If you match on error messages

| When | 1.1.0 | 1.2.0 |
| --- | --- | --- |
| A `deflua` function loaded with `Lua.load_api(lua, Mod, scope: "other")` fails | `docs.two() failed` | `other.two() failed`, the name the script called ([#579](https://github.com/deviceio/lua/pull/579)) |
| `table.sort` cannot compare two tables | `bad argument to 'table.sort' (attempt to compare table with table)` | `attempt to compare table with table` ([#576](https://github.com/deviceio/lua/pull/576)) |
| `string.gsub` with a bad capture in the replacement | `invalid capture index %2 in replacement string` | `invalid capture index %2` ([#497](https://github.com/deviceio/lua/pull/497)) |
| `require` finds nothing | `module 'x' not found` | the same, then one line for each place it looked ([#559](https://github.com/deviceio/lua/pull/559)) |
| A library function is called with an argument missing | `bad argument #1 to 'math.floor' (value expected)` | `bad argument #1 to 'math.floor' (number expected, got no value)` ([#564](https://github.com/deviceio/lua/pull/564)) |
| `string.format` or `string.pack` gets the wrong type | `bad argument to 'string.format' (number expected)` | `bad argument #2 to 'string.format' (number expected, got string)` ([#564](https://github.com/deviceio/lua/pull/564)) |

## If your scripts use string patterns

`string.find`, `match`, `gmatch` and `gsub` often answered "no match" for a pattern that is not valid:

```lua
string.find("a", "a%")
-- 1.1.0: nil
-- 1.2.0: raises "malformed pattern (ends with '%')"
```

If a pattern comes from a user, call these functions through `pcall`. As in standard Lua, the error
comes only when matching reaches the bad part. So `string.find("a", "b[")`, which raised, now returns
`nil`, and `string.gmatch` raises on the first step of the loop, not when you call it. ([#504](https://github.com/deviceio/lua/pull/504))

A table given to `string.gsub` as the replacement is now read through its `__index`, which was
ignored. ([#507](https://github.com/deviceio/lua/pull/507))

## If your scripts call library functions with unusual arguments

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
exist now returns `nil`. ([#525](https://github.com/deviceio/lua/pull/525), [#564](https://github.com/deviceio/lua/pull/564))

## If your scripts define metamethods

- `__unm`, `__len` and `__bnot` functions are called with the same value as both arguments, as in
  standard Lua. An Elixir function used as one now gets a list of two arguments. ([#554](https://github.com/deviceio/lua/pull/554))
- A `__concat` in the metatable that all strings share no longer runs for `1 .. "a"` inside a function.
  At the top level of a script it never did. ([#548](https://github.com/deviceio/lua/pull/548))

## If you compare functions by their text

`tostring(print)` is `function: 0x...`, where it was `function: builtin: 0x...`. The address shown for an
Elixir function is different too, and two large ones can show the same address. Compare functions with
`==`, not by their text. ([#529](https://github.com/deviceio/lua/pull/529), [#559](https://github.com/deviceio/lua/pull/559))

## If you save compiled scripts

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
each script, so that you can compile it again. ([#586](https://github.com/deviceio/lua/pull/586))

## If you turn on garbage collection

Collection is off unless you ask for it with `Lua.new(gc: :auto)` or call `Lua.gc/2`, so this section
changes nothing until you do.

**First, check which tables and functions your Elixir code holds.** A reference such as `{:tref, 12}`,
which you get with `decode: false`, stays good while you make one more call into Lua, and until that call
returns. After that it can be freed unless Lua can still reach it. To keep one, store it in a global with
`Lua.set!/3` or in private storage with `Lua.put_private/3`.
[Holding a reference](untrusted-scripts.md#holding-a-reference) has the full rules.

**Then, check the cost against your own scripts.** With collection on, every call into Lua pays a small
check, about 30 to 40 ns. A collection takes longer the more is in use, and needs spare memory while it
runs. [What it costs and saves](untrusted-scripts.md#what-it-costs-and-saves) and `Lua.gc/2` have
measurements, and the options that make it run less often.

What it does not do:

- It frees only what a script can no longer reach. A script that keeps adding new keys to a global table
  still grows, even if it deletes the old ones.
- It does not run `__gc` functions.
- `:max_instructions` does not count an automatic collection.

What changes for your scripts:

- `collectgarbage()` now collects, and `collectgarbage("count")` gives an estimate of memory in use. A
  script cannot turn the collector off.
- Weak tables work. A weak table is one whose metatable has a `__mode` field, which says that the table
  should not keep its keys or values alive. 1.1.0 ignored the field. Now a full collection removes
  entries that nothing else uses. ([#582](https://github.com/deviceio/lua/pull/582))

## If you use `:sandboxed` or `:exclude`

Nothing breaks. Both options keep working in every 1.x release, without a warning, and are to be removed
in 2.0. New code should use `:sandbox` with `Lua.Sandbox`, and cannot combine it with the older two.
`Lua.new/1` has a table of old and new forms. ([#534](https://github.com/deviceio/lua/pull/534))

## If you copied the `SafeLua` recipe

Copy it again from the [sandboxing guide](https://github.com/deviceio/lua/blob/main/guides/sandboxing.md#limiting-wall-clock-time-and-total-memory). The
old one killed the process that called it when a script ran out of time. ([#534](https://github.com/deviceio/lua/pull/534))

## If you worked around a bug

These gave wrong results, or failed, on 1.1.0. If you wrote code around one, you can remove it.

### Wrong results

- `%` with floats could give a wrong remainder: `1e16 % 3.0` was `0.0` and is now `1.0`. A zero result
  keeps the sign of the first number. ([#545](https://github.com/deviceio/lua/pull/545))
- `goto` could jump to the wrong label when an outer block used the same name later on. ([#563](https://github.com/deviceio/lua/pull/563))
- `__eq`, `__lt` and `__le` functions that return something other than `true` or `false` now give a
  boolean, as in standard Lua. `~=` raised with such an `__eq`. ([#576](https://github.com/deviceio/lua/pull/576))
- `table.sort` uses `__lt` when you give no comparison function. It raised. ([#576](https://github.com/deviceio/lua/pull/576))
- A function called with `Lua.call_function/3` could see an empty `...` if it used `and` or `or`. ([#554](https://github.com/deviceio/lua/pull/554))
- `rawequal(1, 1.0)` is `true`, and NaN is a number everywhere: `string.format("%s", 0/0)` gave
  `table`. ([#517](https://github.com/deviceio/lua/pull/517))
- `string.gsub` with a table keeps the text when the value is missing or `false`. It put the first
  capture there. It also accepts a number as the replacement. ([#507](https://github.com/deviceio/lua/pull/507))
- The pattern `%f[set]`, which matches at the edge of a word, works. ([#504](https://github.com/deviceio/lua/pull/504))
- A set such as `[a-%]]`, and `*`, `+`, `-` or `?` after `%b()` or `%1`, are read as in Lua 5.3. ([#504](https://github.com/deviceio/lua/pull/504))
- `utf8.offset(s, 0, #s + 1)` returns `#s + 1`. ([#517](https://github.com/deviceio/lua/pull/517))
- A string used as `__index` works. ([#517](https://github.com/deviceio/lua/pull/517))

### Errors and crashes

- When a Lua function that your Elixir code called fails, the changes it made before the error are kept,
  and if it raised a table, your Elixir code can read that table. The cost is that catching such an error
  is a little slower. ([#525](https://github.com/deviceio/lua/pull/525))
- An Elixir function that re-raises a failed call, and keeps the original error inside the new one, no
  longer refills the script's instruction budget. ([#521](https://github.com/deviceio/lua/pull/521))
- `tostring` of an Elixir function that holds the same data many times over no longer hangs. ([#529](https://github.com/deviceio/lua/pull/529))
- `g = 1, 2, ...` no longer raises an internal error, and a misplaced `goto` inside a function no longer
  crashes `load` or `Lua.parse_chunk/1`. ([#563](https://github.com/deviceio/lua/pull/563), [#566](https://github.com/deviceio/lua/pull/566))
- A `deflua` function can return a list that starts with a table it was given, such as `[table]`. It was
  refused as a keyword list. ([#497](https://github.com/deviceio/lua/pull/497))
- The error for a character code that is too large, such as `"\300"`, is always valid UTF-8. ([#499](https://github.com/deviceio/lua/pull/499))
- A function made in one state and used in another could read or change the other state's variables by
  accident. ([#578](https://github.com/deviceio/lua/pull/578))
- `os.time` accepts years before -9999 and after 9999 on Elixir 1.16. ([#503](https://github.com/deviceio/lua/pull/503))

### Building and printing source

- <code>Lua.AST.PrettyPrinter</code> writes source that parses back to the same tree. It lost some parentheses,
  comments and escapes, and wrote `- -x` as a comment. ([#499](https://github.com/deviceio/lua/pull/499), [#508](https://github.com/deviceio/lua/pull/508))
- <code>Lua.AST.Builder</code> raises `ArgumentError` for a name that Lua cannot spell, such as `"a b"`. ([#561](https://github.com/deviceio/lua/pull/561))
- The library compiles without warnings on Elixir 1.20. ([#530](https://github.com/deviceio/lua/pull/530))

## If you care about speed

Most scripts run at about the same speed as on 1.1.0. We measured each case below on one machine, with
1.1.0 and then this release.

Faster:

- **Using a table as a stack**, with `t[#t + 1] = x` to add and `t[#t] = nil` to remove. 1.1.0 looked
  through the whole table after each removal, so a long stack was very slow. Adding and removing 2,000
  items went from about 66 ms to 1.2 ms. Setting an item to a new value and then reading `#t` had the
  same problem: doing that 2,000 times went from about 44 ms to 1 ms. ([#586](https://github.com/deviceio/lua/pull/586))
- **Finding text far into a long string.** `string.find` with a pattern that matches only at the end of
  the string took 62 microseconds and now takes 8. Loops with `string.gmatch` and `string.gsub` take
  about 5 to 18% less time. ([#586](https://github.com/deviceio/lua/pull/586), [#593](https://github.com/deviceio/lua/pull/593))
- **Creating a state.** `Lua.new/1` takes 0.3 microseconds, down from 0.5. With the old `:exclude` option
  it takes 1.3, down from 6.8. ([#583](https://github.com/deviceio/lua/pull/583), [#588](https://github.com/deviceio/lua/pull/588))
- **Function calls.** A script that does little but call functions takes about 7% less time. ([#583](https://github.com/deviceio/lua/pull/583), [#586](https://github.com/deviceio/lua/pull/586))
- **Decoding a list of tables** takes about 20 to 35% less time. ([#528](https://github.com/deviceio/lua/pull/528), [#590](https://github.com/deviceio/lua/pull/590))
- **Compiling very large scripts.** A generated script with 16,000 small functions took about 15 seconds
  and now takes 0.2. ([#539](https://github.com/deviceio/lua/pull/539))

Slower:

- **Appending to a string in a loop**, `s = s .. "0123456789"`, takes up to about 6% longer. Part of this
  is the new charge for building strings. We have not found the cause of the rest. ([#581](https://github.com/deviceio/lua/pull/581))
- **Creating closures** (functions made inside other functions) and **calling methods on objects**, as in
  `v:scaled(2):len2()`, take up to about 5% longer in most of our runs. We have not found the cause.
