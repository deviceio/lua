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

## [Unreleased]

## [1.1.0] - 2026-12-22

Read the three "Breaking" groups below before upgrading. Scripts, limits or
host code that worked on 1.0.2 can now raise. Also recompile any `Lua.Chunk`
you stored outside the running node, for example with
`:erlang.term_to_binary/1`: a chunk that uses `goto`, compiled by 1.0.2, raises
`"goto target not found"` on this release, and the other way round.

### Changed

#### Breaking: limits that are stricter by default

- **The element cap is now 1,000,000, was a fixed 10,000,000.** With default
  options these calls now raise on a list of more than 1,000,000 elements,
  where they used to succeed up to 10,000,000: `table.concat` and `table.move`
  ("range too large"), the shift in `table.insert` and `table.remove` ("range
  too large"), and `table.sort` ("array too big", with or without a
  comparator). `table.unpack` raises "too many results to unpack" at the same
  limit. `string.byte`, `utf8.codepoint` and `string.unpack`, which had no
  element cap, now raise past it too. The cap is on by default because most
  hosts run untrusted scripts. A host that works on larger lists raises it
  with `Lua.new(max_table_elements: 10_000_000)`, or removes it with
  `Lua.new(max_table_elements: :infinity)` (#447).
- **Decoding a result of more than 5,000,000 nodes now raises.** With default
  options, `Lua.eval!/3`, `Lua.decode!/2`, `Lua.decode_list!/2` and
  `Lua.get!/3` (unless given `decode: false`) raise a
  `Lua.RuntimeException` ("decoded value exceeds `:max_decode_nodes`") where
  they used to succeed. The count is over every node, not only nodes repeated
  by sharing: the value and each table entry count as one, so a plain flat
  table of 5,000,001 entries raises too. The cap is on by default because most
  hosts run untrusted scripts. A host that returns large results on purpose
  raises it with `Lua.new(max_decode_nodes: 20_000_000)`, or removes it with
  `Lua.new(max_decode_nodes: :infinity)` (#445).
- **The default `:max_string_bytes` (256 MiB) now applies to more calls.**
  `table.concat`, `string.gsub`, `string.format`, `string.pack`, `os.date`,
  `print`, `string.char`, `utf8.char` and `debug.traceback` used to build or
  write results past the ceiling. Each now raises the same catchable
  `"resulting string too large"` error as `string.rep` and `..`, before the
  result is built. A host that needs larger strings raises the option (#426,
  #440).
- **A script near a `:max_instructions` or `:max_call_depth` limit may now
  exceed it**, because work that was free is now counted. `goto` loops,
  metamethods, work done before an error trapped by `pcall`, and every
  re-entry into Lua from native code (`pcall`, `table.sort` comparators,
  `gsub` callbacks, `__call`, `Lua.call_function/3`) are charged, and
  recursion through them raises `"stack overflow"` instead of exhausting the
  host. Pattern matching and stdlib calls whose work grows with their input
  cost one instruction per 16 units of work, so a backtracking pattern raises
  `"instruction budget exceeded"` instead of running for minutes. As a
  measure, each of these needed a budget of 1,000 on 1.0.2: a 1,000-iteration
  loop that is empty, one that calls `pcall` or an `__index` function, one
  followed by a sort of the table with a comparator, and one that runs
  `string.gsub` over 100 characters. The empty loop still needs 1,000; the
  others now need about 2,000, 2,000, 10,000 and 26,000. Check limits you have
  tuned closely (#446, #447).
- **A `%Lua{}` kept from inside a host function no longer gets a fresh
  `:max_instructions` budget.** On 1.0.2, evaluating on it later with
  `Lua.eval!/3` started from zero. It now continues from the instruction tally
  it had inside the callback, and can raise "instruction budget exceeded"
  early. Its call depth also carries over, as it did on 1.0.2. To run more Lua
  later, use the state an evaluation returned, not one captured in a callback
  (#483).

#### Breaking: source that no longer compiles

- **`...` outside a vararg function is now a syntax error.** Source such as
  `local function f() return select('#', ...) end` used to compile, and `f()`
  saw no varargs. It now fails to compile with
  `cannot use '...' outside a vararg function near '...'` and the line of the
  `...`, as in PUC-Lua, so `Lua.eval!/3` raises a `Lua.CompilerException`,
  `Lua.parse_chunk/1` returns it, and `load` returns `nil` plus the message.
  Only the main chunk and a function whose parameter list ends in `...` may
  use it, and a nested function without `...` cannot use its parent's. Declare
  the function with `...` as its last parameter, or pass the values in as
  arguments (#469).
- **A decimal escape above `\255` and a raw carriage return in a short string
  are now syntax errors.** `"\256"` used to compile as the two characters
  `"\25" .. "6"`, and a bare CR inside a `'...'` or `"..."` string used to be
  accepted as part of the string. Both now fail like PUC-Lua, with
  `decimal escape too large near '"\256"'` and `Unclosed string literal`, each
  at the line it occurs. Write `"\0256"` (or `"\25" .. "6"`) for the old
  meaning of `"\256"`, and `\r` or `\13` for a carriage return inside a short
  string; a long string `[[...]]` or a `\` followed by the line break still
  holds one (#468).
- **A literal can no longer be called or indexed directly.** The parser no
  longer applies a call, index or method call to a literal, table constructor,
  function expression, vararg or operator expression. Only a variable, a call
  or a parenthesised expression takes a suffix, as in Lua 5.3 §3.4.10.
  `local t = {}` followed on the next line by `(f)(1)` is now two statements,
  as in PUC-Lua, instead of a call of the table; `{}{}` and `"s"(f)` are now
  syntax errors, as is `"abc":upper()`; write `("abc"):upper()` (#462).

#### Breaking: behavior that changed in scripts and host code

- **`pcall` and `xpcall` return `"error in host function"`** instead of the
  message of an exception raised by host code, which can quote host data.
  Errors raised for the script pass through unchanged. The
  `Failed to encode ...` and `Failed to decode ...` errors from
  `Lua.encode!/2` and `Lua.decode!/2` are host exceptions too, so a host
  function that hits one gives `pcall` the generic message. The
  `Lua.RuntimeException` the host rescues keeps the full text, but its
  `:original` is now an `%ArgumentError{}` (it was a binary), as it is for a
  `deflua` that returns unencoded data (it was a keyword list). Code that
  matched on the old shapes must change. To show a script your own message,
  use `runtime_exception!/1` or return `{:error, reason}`; see "Errors" in the
  `Lua.API` docs (#443).
- **Errors from inside the VM and standard library reach the host as VM
  errors.** A float overflow, `math.log(-1)` or a malformed pattern used to be
  a `Lua.RuntimeException` around a raw Elixir exception. Now `:kind` and
  `:value` are filled where they were `nil`, `:line` and `:source` are filled
  when known, and `:original` is a `Lua.VM.RuntimeError`,
  `Lua.VM.ArgumentError` or `Lua.VM.TypeError` instead of, for example,
  `ArithmeticError` or `FunctionClauseError`. The `:state` field of a
  `Lua.RuntimeException`, and of the exception in its `:original`, is now `nil`
  on an exception raised by a top-level `Lua.eval!/3` or
  `Lua.call_function!/3`: the VM state no longer travels to the host with it.
  Inside a running evaluation, and when evaluating a `%Lua{}` kept from inside a
  callback, a `Lua.RuntimeException` carries the state it carried in 1.0.2. Code
  that matched the old `:original` or read that `:state` must change (#483,
  #489).
- **Some string arguments that were ignored now count.** On 1.0.2 a numeric
  string was silently ignored as the start position of `string.find` and
  `string.match`, the end position of `string.sub` and the limit of
  `string.gsub`: `string.gsub("aaa", "a", "b", "1")` replaced all three and now
  replaces one. An end position that is not a number, such as a table, was
  also ignored by `string.sub` and now raises. An end of `math.huge` or `1e19`
  returned the rest of the string and now raises
  `number has no integer representation`; write `s:sub(i)` or `s:sub(i, -1)`.
  `tonumber("10", "x")` returned `nil` and now raises (#483).
- **`string.rep` rejects a huge negative float count.** `('x'):rep(-1e308)`,
  `-1e100` or `-math.huge` returned `""` on 1.0.2; it now raises
  `number has no integer representation`, as Lua 5.3 does (#483, #489).
- **`math.random` no longer follows the host's `:rand`.** The generator is
  part of the `%Lua{}` value. A host that calls `:rand.seed` to make scripts
  reproducible must call `math.randomseed` in Lua instead. Once a state has
  drawn or seeded, evaluating from that same `%Lua{}` again repeats the same
  numbers: after a warm-up `math.random()`, four evaluations on the kept state
  gave four different numbers on 1.0.2 and give one number now. Pass the
  returned state to the next evaluation, or seed per evaluation (#442).
- **Runtime error line numbers moved for some line breaks.** In a source with
  LF CR line breaks, or with a lone CR inside a long comment, the line in a
  runtime error and in `:line` now matches PUC-Lua. An error on the third line
  of an LF CR source reported line 5 and now reports 3 (#468).
- **Storing under a nil key raises.** `t[nil] = 1`, `rawset(t, nil, 1)` and
  `{[nil] = 1}` now raise "table index is nil", as in PUC-Lua, instead of
  silently succeeding. Reading `t[nil]` still yields `nil`, and a `__newindex`
  handler still receives a nil key (#460).
- **Storing under a NaN key raises.** `t[0/0] = 1` and `rawset(t, 0/0, 1)` now
  raise "table index is NaN" (#458).
- `#` on a string is always its byte count, whatever `__len` the string
  metatable carries, as in PUC-Lua (#458).
- **`#` on a value with no length raises.** `#` on `nil`, a boolean, a number
  or a function now raises `attempt to get length of a <type> value`, as Lua
  5.3 does, instead of returning `0`. Scripts that relied on `#nil == 0` now
  fail; guard with `x and #x or 0` (#422).
- **Boolean keys stay booleans.** Map keys `true` and `false` passed to
  `Lua.set!/3` are no longer turned into the strings `"true"` and `"false"`,
  so a script that read `t["true"]` must now read `t[true]` (#422).
- **NaN is a number across the boundary:** `type(0/0)` is `"number"`,
  `math.type(0/0)` is `"float"`, `tostring(0/0)` is `"nan"`, and
  `Lua.decode!/2` returns `:nan` instead of raising. The Elixir atom `:nan`
  passed to `Lua.set!/3` or `Lua.encode!/2` now becomes a NaN number rather
  than the string `"nan"` (#422).
- **Multiple assignment evaluates every value before assigning any.** For
  locals and parameters Lua 5.3 §3.3.3 requires it. A value that read a local
  assigned earlier in the same statement saw the new value, so a swap
  (`local a, b = 1, 2; a, b = b, a`) returned `2, 2` instead of `2, 1` (#456).
- **Indexed targets are evaluated first.** Multiple assignment evaluates the
  table and key of indexed targets before any assignment, as Lua 5.3 §3.3.3
  requires. `i, a[i] = i+1, 20` now sets `a[3]` (with `i` being 3 before), not
  `a[4]`, and `t, t.x = {}, 1` sets `x` on the old table, including when a
  closure in a target's table or key captures a local that an earlier target
  assigns. Assignments whose targets do not depend on each other compile to
  the same code as before (#459).
- **Upvalue numbers seen by `debug.getupvalue` and `debug.setupvalue`
  changed** to match PUC-Lua. A closure now captures `_ENV` only if it uses a
  global, and at its first use, so upvalue 1 of a closure over a local is that
  local, not `_ENV`. `debug.setupvalue(f, 1, v)` can therefore change a
  different variable than before; look upvalues up by name. Both functions are
  available in the default sandbox (#433).
- **Bad arguments to some built-ins raise.** `rawget`, `rawset`, `rawequal`,
  `next`, `getmetatable`, `setmetatable`, `tostring`, `tonumber` and `select`
  raise Lua's `"bad argument"` errors instead of an Elixir exception or a
  silent default (#443).
- `tonumber("--1")` and `tonumber("--5", 10)` return `nil`, as Lua does. They
  were accepted and returned `1` and `5` (#444).

#### Other changes

- `:lua` now lists `:crypto` in `extra_applications`; `math.random` seeds from
  it. A release or an escript includes it through the application
  dependencies, and the Erlang/OTP install that builds it must provide
  `crypto` (#442).
- The decoded shape of a table on a cycle that is reached by more than one
  path changed. It is decoded once, with the cuts it got on the first path,
  and that term is reused on the later paths, so a later path can hold a
  `{:tref, id}` (a `:circular` mark in a `decode: false` result) where it used
  to hold the table's contents. This affects `Lua.eval!/3`, `Lua.decode!/2`
  and `Lua.decode_list!/2` (#445).
- `Lua.decode!/2` of nested tables takes about 40 to 70% longer than 1.0.2
  (about 0.2 µs more per nested record), the cost of the decode size cap
  (#445).
- `table.sort` with a comparator calls it O(n log n) times, not O(n²). It is
  now a merge sort, so a comparator with side effects sees the pairs in a
  different order (#447).
- `string.gmatch` matches lazily, one match per iteration (#447).
- A `string.gmatch` loop that runs to the end is faster, and its iterator is
  then dropped from the state, so a script that runs many such loops in one
  evaluation does not slow down as it goes. `string.gsub` copies each
  unmatched stretch of the subject once instead of byte by byte (#490).
- A top-level `Lua.call_function/3` or `call_function!/3` starts from a fresh
  `:max_instructions` budget, like `Lua.eval!/2`, so a host that keeps one
  `%Lua{}` can call it any number of times. A call made from a host function
  during an evaluation still charges that evaluation. A top-level call itself
  counts as one level of `:max_call_depth` and one instruction (#446).

### Added
- `Lua.new/1` option `:max_table_elements` caps the elements one stdlib call
  may produce or walk, now also for `string.byte`, `string.unpack`,
  `utf8.codepoint` and `table.insert`/`remove`. It is on by default; see
  "Changed" above (#447).
- `Lua.new/1` option `:max_decode_nodes` caps the expanded size of a decoded
  result. It is on by default (5,000,000); see "Changed" above (#445).
- `Lua.VM.Display.Table`'s public `:peek` field can now be `:truncated`, for a
  table past `:max_decode_nodes` in a `decode: false` result. Code that
  matches `:peek` against a list, a map or `:circular` needs a clause for it
  (#445).

### Fixed

#### Compiler and parser

- A generic `for` whose only expression is not a call, such as
  `for _ in it do` with `it` a local, an upvalue, a parameter, a table field
  or a function literal, now calls that value as the iterator with nil state
  and control values. It used to call whatever the register beside it held, so
  it raised `attempt to call a nil value`, most visibly inside a recursive
  local function iterating over itself, or ran the wrong function (#463).
- A generic `for` with two expressions, such as `for k, v in f, s do`, now
  starts with a nil control value instead of whatever a register held, which
  could raise `invalid key to next`. A call or `...` in last position now
  fills the remaining state and control slots, and a parenthesised call such
  as `for x in (f()) do` is cut to its first value, as in Lua 5.3 (#465).
- A local captured by a closure no longer goes stale when it is written inside
  a `for`, `while`, `repeat` or `goto` loop before the closure is created: the
  write now reaches the closure's cell, so the closure reads the new value
  like PUC-Lua does
  (`local x; for i=1,2 do x=i; fns[i]=function() return x end end` printed
  `1,1` instead of `1,2`) (#441).
- Line numbers in syntax errors now count a CR, an LF CR pair and a CR LF pair
  as one line break everywhere: in code, after a `--` comment, after `\z` in a
  string and inside long comments (which missed a lone CR). The error line now
  matches `luac` (#468).
- Long numerals convert in linear time. A long integer literal made
  `Lua.parse_chunk/1` raise `ArithmeticError`, and `tonumber`, string
  arithmetic and `string.pack` did quadratic bignum work before failing
  (#444).
- Malformed hexadecimal numerals (`0x.`, `0x1p`) are a "Malformed number"
  parse error instead of evaluating to `0.0` or `1.0`, and hexadecimal floats
  are correctly rounded (#444).
- Numerals past the double range no longer fail: the literal `1e400` is now
  `math.huge`, which is `1.0e308` in this VM (it was a compile error) and
  `tonumber("1e400")` returns the same (it was `nil`) (#444).
- A decimal integer too large for 64 bits converts to the nearest float. Some
  of those past 2^64 were one unit in the last place off (#444).
- A local declared after a loop could read the value of a variable that a
  closure made inside the loop had captured. After
  `for i=1,2 do fns[i]=function() return i end end`, `local x=10` followed by
  a closure returning `x` gave `2` instead of `10` (#479).
- Recursion that writes to a table at each level, or that passes through
  `__index`, `__newindex`, or an arithmetic, comparison, concatenation or length
  metamethod, takes time in proportion to its depth. In 1.0.2 the time grew with
  the square of the depth (#492).

#### Standard library and host API

- `print` no longer crashes on a string that is not valid UTF-8, for example
  `print(string.char(255))` or a `string.gsub` that splits a multi-byte
  character. On a byte (latin1) output device it writes the string's bytes
  exactly as Lua does, which also fixes `print("日本")` raising there and
  `print("é")` writing `e9` instead of `c3 a9`. A Unicode device (the usual
  stdout, `capture_io`) cannot take an invalid byte, so each run of invalid
  bytes is written as the Latin-1 characters with those byte values
  (`string.char(255)` prints `ÿ`, not byte `ff`); valid UTF-8 in the same call
  is written unchanged and a line is still written in one request (#467).
- Passing a decoded table (a list of `{key, value}` pairs) back to
  `Lua.set!/3` or `Lua.encode!/2` raises a `Lua.RuntimeException` that says to
  build a map with `Map.new/1`, instead of a bare `FunctionClauseError`
  (#421).
- `Lua.set!/3` raises a `Lua.RuntimeException` (`Failed to encode ...`) for a
  value it cannot encode, such as a pid, instead of a bare
  `FunctionClauseError` (#422).
- `os.date` raises a Lua error for an out-of-range time instead of an Elixir
  `ArgumentError` (#443).
- `os.time` normalises out-of-range date-table fields the way C `mktime` does
  (e.g. `day = 0` is the last day of the previous month, `month = 13` is
  January of the next year) instead of raising a `MatchError`. Date-table
  fields are now validated like PUC-Lua's `os.time`: a field that does not
  convert to an integer raises `field 'X' is not an integer`, and one outside
  the C `int` range raises `field 'X' is out-of-bound` instead of returning an
  integer beyond 64 bits (#439).
- `string.pack` accepts any numeral string for an integer argument, such as
  `" 0x10 "` or `"1e2"`. It previously accepted only a decimal integer string
  and raised `bad argument (number expected)` for the rest (#444).
- An error the VM or the standard library raises internally reaches `pcall` and
  `xpcall` with a Lua message instead of an Elixir one. A missing or malformed
  pattern gave "no function clause matching ...", and an `__index` or
  `__newindex` that is neither a table nor a function gave "no case clause
  matching ...". `math` functions outside their domain or range and
  `os.difftime` now say "number out of range" instead of "bad argument in
  arithmetic expression" (#483).
- `%` with a very large dividend or a very small divisor returns the remainder
  instead of failing: `1.7976931348623157e308 % 3` is `2.0` and `1.0 % 5e-324`
  is `0.0` (#483).
- Numeric strings are accepted where Lua 5.3 takes a number and they used to
  be rejected: the positions of `string.sub` and `string.byte`, the count and
  separator of `string.rep`, the arguments of `string.char` and the numeric
  specifiers of `string.format`. `string.sub` also accepts a float with an
  integer value, such as `2.0`, as a position (#483).
- `string.find` with a pattern that holds no special character searches for it
  as text, as Lua 5.3 does: `("a"):find(")")` returns `nil` and
  `("a)"):find(")")` returns `2, 2` instead of failing (#483).
- `math.type` and `math.tointeger` ignore extra arguments instead of failing
  (#483).
- `tonumber` accepts a base written as a string, as Lua 5.3 does:
  `tonumber("10", "16")` is `16` (#483).
- `pcall` and `xpcall` keep the writes a function made before the error they
  trap, as in PUC-Lua. Writes made before an error from inside the library,
  such as a malformed pattern or a float overflow, or from a host function,
  used to be lost. `Lua.call_function/3` also keeps them when a host function
  raised. A host function that rescues an error from `Lua.call_function!/3` or
  `Lua.eval!/3` still has the state it held before the call, without those
  writes. When it lets the error through to an enclosing `pcall`, the writes of
  the nested call are lost too, as in 1.0.2, with one exception that also
  matches 1.0.2: a nested `Lua.eval!/3` keeps them when the error is a
  `Lua.RuntimeException` from a host function or from `load` (#483, #489).
- `Exception.message/1` on an error that left nested host callbacks
  (`Lua.call_function!/3` inside a host function, again and again) takes time
  in proportion to the depth. It grew with the square of the depth, and took
  about 5 seconds at 50,000 levels. The message itself is unchanged (#493).

#### Sandbox limits

- A host function that a running script calls no longer refreshes the script's
  `:max_instructions` budget when it calls `Lua.eval!/2` (or evaluating a
  loaded chunk) on the state it was given and returns the resulting state. The
  nested evaluation is charged to the running budget; a top-level evaluation
  still starts with a fresh one. A callback that returns the state it was
  handed instead still drops the nested count, as on 1.0.2 (#466, #481).
- Work done before an error that `pcall` or `xpcall` traps stays charged to
  `:max_instructions`, including an error from the library or one that passes
  through a host function. A script could refund it and run far past its
  budget. A host function that rescues an error itself and returns the state
  it was handed still drops that count (#483).
- Converting a numeric string argument to a number counts against
  `:max_instructions` in proportion to its length (#483).
- `math.random` and `math.randomseed` use a generator kept in the VM state, so
  a script can no longer reseed or draw from the host process's `:rand` state
  (#442).
- A `__call` chain through callable tables is hop-limited like `__index`
  (#446).
- Passing many values through a call (`table.unpack`, `...`) is linear, not
  quadratic (#447).
- Patterns raise `"too many captures"` past 32 captures and
  `"pattern too complex"` past 200 nested backtracks, as in PUC-Lua (#447).
- Decoding walks a shared table once instead of once per path, so a few tables
  referencing each other no longer expand exponentially after the script ends
  (#445).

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

[1.1.0]: https://github.com/tv-labs/lua/compare/v1.0.2...v1.1.0
[1.0.2]: https://github.com/tv-labs/lua/compare/v1.0.1...v1.0.2
[1.0.1]: https://github.com/tv-labs/lua/compare/v1.0.0...v1.0.1
[1.0.0]: https://github.com/tv-labs/lua/compare/v0.4.0...v1.0.0
[1.0.0-rc.3]: https://github.com/tv-labs/lua/compare/v1.0.0-rc.2...v1.0.0-rc.3
[1.0.0-rc.2]: https://github.com/tv-labs/lua/compare/v1.0.0-rc.1...v1.0.0-rc.2
[1.0.0-rc.1]: https://github.com/tv-labs/lua/compare/v1.0.0-rc.0...v1.0.0-rc.1
[1.0.0-rc.0]: https://github.com/tv-labs/lua/compare/v0.4.0...v1.0.0-rc.0
[0.4.0]: https://github.com/tv-labs/lua/compare/v0.3.0...v0.4.0
[0.3.0]: https://github.com/tv-labs/lua/compare/v0.2.1...v0.3.0
[0.2.1]: https://github.com/tv-labs/lua/compare/v0.2.0...v0.2.1
[0.2.0]: https://github.com/tv-labs/lua/compare/v0.1.1...v0.2.0
[0.1.1]: https://github.com/tv-labs/lua/compare/v0.1.0...v0.1.1
[0.1.0]: https://github.com/tv-labs/lua/compare/v0.0.22...v0.1.0
