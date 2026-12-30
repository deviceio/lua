# Security and sandboxing

`Lua` is designed to run untrusted scripts, but running untrusted code
safely takes more than calling `Lua.eval!/2`. There are three layers to
think about, from "what a script is allowed to *do*" down to "how much it
is allowed to *consume*":

1. **Capability sandboxing** — which standard-library functions the
   script can call (filesystem, OS, module loading, …).
2. **Resource limits** — bounds on a single script's allocations and
   recursion, enforced inside the VM.
3. **Host-level isolation** — hard limits on wall-clock time and total
   memory, which the VM cannot enforce on its own and which are *your*
   responsibility.

This guide covers all three.

Most examples here show one setting at a time and leave the rest at its default,
and many of those defaults are generous or `:infinity`. To run a script you do
not trust, use them together, as in [Putting it together](#putting-it-together).

## Capability sandboxing

### The default

`Lua.new/0` sandboxes the dangerous corners of the standard library. A
sandboxed function raises when called, so the script can still *refer* to it
but cannot *use* it:

* **Filesystem / IO** — the whole `io` library, until you [give scripts a file
  system](files.md)
* **Operating system** — `os.execute`, `os.exit`, `os.getenv`,
  `os.remove`, `os.rename`, `os.tmpname`
* **Code loading** — `require` and `package`, `load`, `dofile`
* **Introspection** — every `debug` function except `debug.traceback` and
  `debug.getinfo`

Everything else — `string`, `table`, `math`, `utf8`, metatables,
coroutine-free control flow — remains available.

```elixir
# os.exit is sandboxed by default
{[false, message], _} =
  Lua.eval!(Lua.new(), "return pcall(os.exit)")

message =~ "sandboxed"
#=> true
```

### Choosing what a script can call

`Lua.Sandbox` builds another selection. Name a function the way a script
spells it, or a whole library as an atom:

```elixir
alias Lua.Sandbox

# The default, and one function more
Lua.new(sandbox: Sandbox.allow("os.getenv"))

# The default, and one function less
Lua.new(sandbox: Sandbox.block("string.rep"))

# Dates and times, and nothing else of os
Lua.new(sandbox: Sandbox.block(:os) |> Sandbox.allow(["os.time", "os.date", "os.clock"]))

# These libraries only
Lua.new(sandbox: Sandbox.only([:base, :string, :table, :math]))

# Everything, for scripts you trust like your own code
Lua.new(sandbox: Sandbox.trusted())
```

| Verb | What a script finds |
| :--- | :------------------ |
| `allow` | the function works |
| `block` | the function is there, and raises `"... is sandboxed"` when called |
| `remove` | `nil`, as if Lua never had the function |

`block` tells the author of a script why a call failed. `remove` is for scripts
that test for a function before they use it.

A name that does not exist raises `ArgumentError`, so a typo cannot leave a
function open. `Lua.Sandbox.allowed?/2` answers what a sandbox allows, and
`Lua.Sandbox.of/1` gives the sandbox of a state you already have.

### Which files `require` can read

Allowing `require` does not give a script the filesystem. `require` reads files
only from the directories the host names:

```elixir
lua = Lua.new(sandbox: Lua.Sandbox.require_from("priv/lua"))
```

`require("a.b")` reads `priv/lua/a/b.lua`. For another layout give a pattern,
such as `"priv/lua/?/init.lua"`, or a list. `Lua.set_lua_paths/2` changes the
patterns of a state that already exists. With none set, `require` reads no file.

`package.path` shows a script those patterns. Assigning it or `package.cpath` is
accepted and has no effect on where `require` looks, and replacing the whole
`package` table does not widen the search. A module name cannot contain `/`, `\` or a NUL byte, or have an empty
part between dots, so it cannot lead out of the directory a pattern names.
Symlinks inside that directory are followed.

Every file a pattern can match is one a script can run, and a parse error in it
quotes its lines back to the script. Point the patterns at directories that hold
only the modules you mean to share, and that nothing untrusted can write to.

`require_from` opens `require` and nothing else: `load`, `dofile` and the `io` and
`os` functions keep their own setting.

For modules that are not on disk, and for third-party libraries, see
[`require` and third-party libraries](require-and-libraries.md).

### Sandboxing a single path

`Lua.sandbox/2` sandboxes one path of a state you already have. It also takes the
path of a function you added yourself, which `Lua.Sandbox` does not know:

```elixir
lua =
  Lua.new()
  |> Lua.set!([:mail, :send], fn [to, body] -> [MyApp.Mail.send(to, body)] end)
  |> Lua.sandbox([:mail, :send])
```

### The `debug` library

The `debug` functions reach inside other functions and tables. With
`debug.getupvalue` and `debug.setupvalue` a script reads and replaces the
variables a function captured, including its `_ENV`, and with
`debug.getmetatable` and `debug.setmetatable` it reads and removes a metatable
locked with `__metatable`. So the default sandbox leaves only
`debug.traceback` and `debug.getinfo`.

A host whose own scripts need one of the others names it, or opens them all
with `Lua.Sandbox.allow(:debug)`:

```elixir
lua = Lua.new(sandbox: Lua.Sandbox.allow(["debug.getmetatable", "debug.setmetatable"]))
```

Give these only to scripts you trust with everything in the state.

### The older form, still supported in 1.x

Before `Lua.Sandbox`, `Lua.new/1` took two lists of paths. Both options still
work and behave as they always did. New code should use `:sandbox`, which cannot
be combined with them.

| Older form | With `Lua.Sandbox` |
| :--------- | :----------------- |
| `exclude: [[:os, :getenv]]` | `sandbox: Sandbox.allow("os.getenv")` |
| `exclude: [[:require], [:package]]`, then `Lua.set_lua_paths/2` | `sandbox: Sandbox.require_from("priv/lua")` |
| `sandboxed: []` | `sandbox: Sandbox.trusted()` |
| `sandboxed: [[:os, :exit]]` | `sandbox: Sandbox.block(Sandbox.trusted(), "os.exit")` |
| the default list and `[:string, :rep]` | `sandbox: Sandbox.block("string.rep")` |

> #### `:sandboxed` replaces the default list {: .warning}
> `sandboxed: [[:string, :rep]]` closes `string.rep` and opens everything else,
> `load`, `require`, `os.getenv` and the `debug` library included. If you meant
> the default and one function less, use `Sandbox.block("string.rep")`.

`:exclude` removes entries of the default list, path for path. A library that is
listed one function at a time, such as `debug`, is opened one function at a
time: `exclude: [[:debug]]` allows nothing.

## What the sandbox does not protect

`allow`, `block` and `remove` decide which standard-library functions a script
can call. What they close stays closed: a script finds no other way to the
function through `_G`, `package.loaded`, `require` or a metatable. They leave
three things to you:

* **Functions you add.** What you set with `Lua.set!/3` or `deflua` always works,
  also under a name the sandbox blocks. Each one can do what your code in it does.
* **Work and memory.** Even `Sandbox.only(:string)` can loop or build large
  strings. The limits in the rest of this guide are for that.
* **Lua code in the same state.** The sandbox does not wall off the Lua code you
  run in a state from the script you run after it: the two share tables, and
  your functions run on the values the script passes them.

The last one is easy to get wrong in two ways.

**A read-only proxy can be written over.** `rawset` puts a key on the proxy
itself, where it is found before `__index` is asked:

```elixir
{_, lua} =
  Lua.eval!(Lua.new(), """
  local settings = {mode = "safe"}
  config = setmetatable({}, {
    __index = settings,
    __newindex = function() error("config is read-only") end,
    __metatable = "locked"
  })
  """)

{[mode], _} = Lua.eval!(lua, ~s|rawset(config, "mode", "unsafe") return config.mode|)

mode
#=> "unsafe"
```

**A Lua local is not a safe place for a secret.** A function that passes a
captured value through an operator hands it to any metamethod the script
supplies for the other side:

```elixir
{_, lua} =
  Lua.eval!(Lua.new(), """
  local api_key = "EXAMPLE_KEY"
  function sign(body) return api_key .. body end
  """)

{[leaked], _} =
  Lua.eval!(lua, """
  local leaked
  local body = setmetatable({}, {__concat = function(key) leaked = key return "" end})
  sign(body)
  return leaked
  """)

leaked
#=> "EXAMPLE_KEY"
```

Keep secrets, and anything a script must not change, in Elixir: in the closure
of a function you expose with `Lua.set!/3` or `deflua`, or in private storage
(`Lua.put_private/3`). A script can call the function but cannot read what it
holds:

```elixir
api_key = "EXAMPLE_KEY"

lua =
  Lua.set!(Lua.new(), [:sign], fn [body] when is_binary(body) ->
    [Base.encode16(:crypto.mac(:hmac, :sha256, api_key, body))]
  end)
```

## Resource limits (always on)

Several standard-library functions take a size or count argument that an
attacker can inflate to force a huge allocation — the classic
`string.rep("x", 1e15)` "allocate until the host dies" attack. `Lua`
computes the resulting size *before* allocating and raises a catchable
error when it would be unreasonable, so the attempt fails in microseconds
instead of exhausting memory.

These guards are always on and need no configuration. They cover:

| Operation | Guard | Error (catchable with `pcall`) |
| :-------- | :---- | :----------------------------- |
| `string.rep`, the `..` operator, `string.format`, `string.gsub`, `string.pack`, `table.concat`, `os.date` | result larger than the string ceiling (default ~256 MiB) | `resulting string too large` |
| `string.format` width/precision | field wider than 99 | `invalid conversion` |
| `table.unpack`, `string.byte`, `utf8.codepoint`, `string.unpack` | more than 1M results (`:max_table_elements`) | `too many results to unpack`, `string slice too long`, `too many results` (`string.unpack`) |
| `table.concat`, `table.move`, and the shift in `table.insert` / `table.remove` | range wider than 1M (`:max_table_elements`) | `range too large` |
| `table.sort` | list longer than 1M (`:max_table_elements`) | `array too big` |
| Patterns | more than 32 captures, or more than 200 levels of backtracking | `too many captures`, `pattern too complex` |
| `load` (when enabled) | reader returns more than the string ceiling in total | `resulting string too large` |

```elixir
{[false, message], _} =
  Lua.eval!(Lua.new(), ~s|return pcall(string.rep, "x", 1e15)|)

message =~ "resulting string too large"
#=> true
```

Because these surface as ordinary Lua errors, a script can even recover
from them with `pcall`.

The element ceiling is on by default at 1,000,000, and `:max_table_elements`
changes it. It was a fixed 10,000,000 before, so `table.concat`,
`table.move`, `table.insert`, `table.remove` and `table.sort` on a list of
more than 1,000,000 elements now raise unless you raise it. Pass
`:infinity` to remove it:

```elixir
lua = Lua.new(max_table_elements: 10_000_000)
```

The string ceiling is configurable via `:max_string_bytes`:

```elixir
lua = Lua.new(max_string_bytes: 16 * 1024 * 1024)
```

> #### Pair the ceiling with your heap cap {: .warning}
> If you run the VM inside a process capped with `:max_heap_size` (see
> below), set `:max_string_bytes` comfortably *below* that cap. The
> default ceiling permits strings large enough that a smaller heap cap
> would have to catch them instead — and `max_heap_size` only kills when
> a garbage collection happens to observe the oversized live set, which
> makes the outcome timing-dependent. With the ceiling under the cap,
> string bombs are always refused deterministically and the heap cap
> stays what it should be: a backstop for what the VM cannot pre-compute.

## Functions a script combines

A host function that wraps functions a script hands it, such as a `compose` or
`memoize` combinator, lets a script capture one function twice, then capture the
result twice, and so on. The BEAM walks such a term by every path when it hashes
or compares it, in one call that no budget can interrupt. All of this needs a
host callback that wraps script-supplied functions. A sandbox with no such
callback is not exposed to it.

While Lua is running, each function a callback wraps (`Lua.set!/3`,
`Lua.encode!/2`) is measured:

  * The script pays for the measurement out of `:max_instructions`, including
    when the function is refused. The measurement stops where the budget does.
  * A function that holds more than `:max_shared_function_words` (default
    1,000,000) words on account of capturing wrapped functions more than once
    raises `Lua.RuntimeException`.
  * A function that captures more than `:max_function_terms` (default
    4,000,000) terms raises too. To serve a data set larger than that, keep it
    outside the closure.

While no Lua is running, nothing is charged and `:max_function_terms` refuses
nothing, so a host can set up a callback over as much data as it needs.
`:max_shared_function_words` still applies: a callback can wrap a script's
functions into a `%Lua{}` other than the one it was handed, one that nothing is
running on. So a host that itself stacks layers between evaluations, each
`Lua.set!/3` capturing the function before it twice, is refused too. A function
capturing more than `:max_function_terms` terms is not measured while nothing
runs, so neither limit refuses it.

Both options take a positive integer or `:infinity`:

```elixir
lua = Lua.new(max_shared_function_words: 5_000_000, max_function_terms: :infinity)
```

Measuring reads what a callback captures, so wrapping takes time linear in it. A
callback that returns a closure capturing the very term it captured itself does
not read that term again, as long as the term holds no function and no `%Lua{}`.
A part taken out of it is another term, read on every call:

```elixir
# `cfg` is read when `:open` is set, not on each call.
lua =
  Lua.set!(lua, [:open], fn _args, lua ->
    {get, lua} = Lua.encode!(lua, fn [key] -> [cfg.rows[key]] end)
    {[get], lua}
  end)

# `rows` is read on every call to `open`.
lua =
  Lua.set!(lua, [:open], fn _args, lua ->
    rows = cfg.rows
    {get, lua} = Lua.encode!(lua, fn [key] -> [rows[key]] end)
    {[get], lua}
  end)
```

### What this does not bound

The limits are on what one function holds because it captures wrapped functions
twice. They are not a limit on how long hashing or comparing a function takes.

  * Data captured again at every layer is not counted. A combinator that captures
    one function and the same large value in each new layer makes functions
    whose walk grows with the number of layers.
  * Using such a function as a table key, or comparing two of them with `==`,
    still walks all of it in one call.
  * Sending a state to another process (a `Task`, a `GenServer` call) copies what
    functions share once for every path to it. `tostring` and `print` of a
    function are cheap however much it holds. Two large functions, or two that
    were not measured, that differ only deep inside what they captured can print
    the same address while `==` still tells them apart.
  * A callback that wraps into a `%Lua{}` other than the one it was handed, such
    as one it kept from set-up or a new one, is held to
    `:max_shared_function_words` only. It is not charged.
  * The charge travels with the state. A callback that wraps a function and
    returns the `%Lua{}` it was given, dropping the new one, drops the charge.
  * A `{:native_func, fun}` tuple a host builds by hand is not measured.

## Call depth

By default the VM places no limit on call depth, so deeply recursive or
runaway-recursive scripts can grow the host process stack until it
crashes. Set `:max_call_depth` to bound it; exceeding the limit raises a
catchable `"stack overflow"`:

```elixir
lua = Lua.new(max_call_depth: 200)

{[false, message], _} =
  Lua.eval!(lua, "local function f() return f() end return pcall(f)")

message =~ "stack overflow"
#=> true
```

> #### Tail calls count {: .info}
> This VM does not implement tail-call optimization, so a call in tail
> position (`return f(x)`) consumes a frame like any other. A finite
> `:max_call_depth` therefore also bounds tail recursion — including
> loops that PUC-Lua would run forever. Leave the default `:infinity`
> if you rely on unbounded tail recursion.

## Limiting CPU work

The first defense against a runaway script (`while true do end`, a tight
numeric loop) is `:max_instructions` — an **in-VM instruction budget**
that terminates the evaluation deterministically, without a host `Task`
or wall-clock timeout:

```elixir
lua = Lua.new(max_instructions: 1_000)

{[false, message], _} =
  Lua.eval!(lua, "return pcall(function() while true do end end)")

message =~ "instruction budget exceeded"
#=> true
```

`:max_instructions` defaults to `:infinity` (no bound). A finite budget is
counted at loop back-edges and call boundaries — never per opcode, so the
default path carries no cost — and is fresh for each top-level
`Lua.eval!/2`. Exhausting it raises a catchable
`"instruction budget exceeded"` error, so a script recovers with `pcall`
just like it does from the allocation guards above. Because the budget is
enforced inside the VM, it needs no extra process and it bounds CPU work
even for code that never yields to the scheduler.

Pattern matching and stdlib work are charged to the same budget: a pattern
step, a byte scanned or built, an element visited or returned, or a table
followed in an `__index` or `__newindex` chain costs one unit, and 16 units
count as one instruction. A backtracking pattern such as
`string.find(("a"):rep(30), ("a*"):rep(10) .. "b")` therefore raises
`"instruction budget exceeded"` instead of running for minutes.

> #### Set `:max_instructions` for untrusted scripts {: .warning}
> With `:max_instructions` unset (`:infinity`, the default), nothing bounds
> that work: an exponential pattern still runs until it finishes. A host that
> runs untrusted scripts must set a finite `:max_instructions`.

> #### Instruction budget vs wall-clock time {: .info}
> `:max_instructions` bounds *work*, not *elapsed time* — a fixed budget
> executes the same number of instructions no matter how loaded the host
> is. For a hard wall-clock ceiling ("no script may run longer than one
> real second regardless of what it does"), pair it with the process
> wrapper below.

### Budgets and host functions

The `%Lua{}` handed to a host function belongs to the running evaluation. An
evaluation made with it is charged to the running budget, and those
instructions stay charged only when the callback returns the state that
evaluation produced:

```elixir
Lua.set!(lua, [:run], fn [code], state ->
  {results, state} = Lua.eval!(state, code)
  # Returning `results` alone would drop the instructions `code` ran.
  {results, state}
end)
```

A nested evaluation that fails has no state to return, so its instructions
travel on the error. Keep the rescued exception when you raise your own, or the
count is dropped:

```elixir
Lua.set!(lua, [:run], fn [f], state ->
  try do
    Lua.call_function!(state, f, [])
  rescue
    error ->
      # Stays charged: the new exception keeps `error`.
      reraise Lua.RuntimeException, error, __STACKTRACE__
      # Dropped: `raise "run failed: " <> Exception.message(error)`
  end
end)
```

A host function that rescues the error and returns drops the count too, because
the state it returns never ran that work.

To run more Lua later, use the state an evaluation returned. A state kept from
inside a callback and evaluated later continues from the instruction tally and
call depth it had inside the callback, and does not get a fresh budget:

```elixir
{_, lua} = Lua.eval!(lua, script)
Lua.eval!(lua, next_script)         # fresh budget
Lua.eval!(kept_state, next_script)  # kept from a callback: no fresh budget
```

## Bounding compile cost

A script is lexed, parsed and compiled before it runs. For source you hand to
`Lua`, `:max_instructions` and `Lua.set_deadline/2` do not limit that work. It
grows with the size of the source, and can use several hundred bytes of memory
for each byte of it. Two options of `Lua.new/1` bound it.

`:max_source_bytes` refuses source that is too large, before it is read. It is
off by default. Choose the limit from the largest script you expect:

```elixir
lua = Lua.new(max_source_bytes: 64 * 1024)
untrusted_source = String.duplicate("x = 1 ", 100_000)

result =
  try do
    {:ok, Lua.eval!(lua, untrusted_source)}
  rescue
    error in Lua.CompilerException -> {:error, Exception.message(error)}
  end

{:error, message} = result
message =~ "max_source_bytes"
#=> true
```

`:max_nesting_depth` refuses deeply nested source. The default is 200, PUC-Lua's
own limit, and the levels are counted as PUC-Lua counts them.
`max_nesting_depth: :infinity` turns it off:

```elixir
lua = Lua.new()
source = "return " <> String.duplicate("{", 500) <> String.duplicate("}", 500)

message =
  try do
    Lua.eval!(lua, source)
  rescue
    error in Lua.CompilerException -> Exception.message(error)
  end

message =~ "too many C levels"
#=> true
```

Both apply to `Lua.eval!/2`, `Lua.load_chunk!/2`, `Lua.load_file!/2`, `load` and
`require`. Neither applies to `Lua.parse_chunk/1` or the `~LUA` sigil, which
take no state.

With the nesting limit on, compile time grows linearly with the size of the
source. With it off, one shape does not: many `goto` statements buried under many
nested blocks, all aimed at a label far outside them, cost the number of `goto`s
times the depth.

A script can also compile code while it runs, with `load` (blocked by default)
and `require` (needs paths you configure). That work is charged to
`:max_instructions`, 4 instructions for every byte of source, before the compile
starts, and the deadline is checked then too. So a budget of 1,000,000 lets one
evaluation compile about 250 KB, and a script that asks for more gets
`instruction budget exceeded`. The charge follows the size alone, so a long
string or comment costs as much as code of the same length. A module that is
already in `package.loaded` costs nothing.

The process wrapper in the next section bounds the time and memory of compiling
too, because `Lua.eval!/2` compiles in the process that calls it.

## Limiting wall-clock time and total memory

For most scripts, `Lua.set_deadline/2` with an instruction budget is enough. Both
stop a loop that never ends, in the calling process, with an ordinary Lua error:

```elixir
lua =
  Lua.new(
    max_instructions: 10_000_000,
    max_call_depth: 200,
    max_string_bytes: 1024 * 1024,
    max_table_elements: 100_000,
    max_decode_nodes: 100_000
  )
  |> Lua.set_deadline(1_000)

{:error, message} =
  try do
    Lua.eval!(lua, "while true do end")
  rescue
    error in Lua.RuntimeException -> {:error, Exception.message(error)}
  end
```

A deadline is checked between steps, so a single long step can pass it by
seconds. Only killing the process from outside is a hard limit. Set the deadline
before each evaluation, since time that is up stays up.

Neither limits the memory of the host process. A script can still accumulate
memory in ways the per-operation guards don't catch (for example, growing a
table in a loop). A hard limit on time, and any limit on total memory, have to be
enforced by the BEAM, around the call.

A state you keep and run many scripts on also holds on to everything they
allocated. `Lua.new(gc: :auto)` frees what is no longer reachable, between calls
and while a script runs (see `Lua.new/1` for what it cannot free during a run,
and `Lua.gc/2` for the rules about references your Elixir code and your
callbacks hold). A script cannot switch it off. It puts no limit on memory, so
it replaces none of the above.

For those hard limits, run the script in a **separate, monitored process** with
a timeout and a heap ceiling:

```elixir
defmodule SafeLua do
  # ~64 MB, in heap words (8 bytes/word on a 64-bit VM).
  @heap_words 8_000_000
  @timeout_ms 1_000
  # What the caller may be sent, in words.
  @max_result_words 1_000_000

  def run(lua, source) do
    # Monitored, not linked: however the worker ends, the caller gets one
    # message and is never killed with it.
    {worker, ref} =
      spawn_monitor(fn ->
        # CRITICAL: include_shared_binaries: true. Without it, max_heap_size
        # counts only the process heap, NOT off-heap reference-counted
        # binaries (>64 bytes) — so a binary bomb would slip past the limit.
        # This option requires OTP 27+.
        Process.flag(:max_heap_size, %{
          size: @heap_words,
          kill: true,
          error_logger: false,
          include_shared_binaries: true
        })

        # Without a link, the worker outlives a caller that is killed. This
        # stops a loop that is then left on its own.
        lua = Lua.set_deadline(lua, 2 * @timeout_ms)

        {result, _lua} = Lua.eval!(lua, source)

        # The caller gets a copy, outside the heap limit. A function in the
        # result is small here and can be huge there.
        if :erts_debug.flat_size(result) > @max_result_words,
          do: exit(:result_too_large),
          else: exit({:ok, result})
      end)

    receive do
      {:DOWN, ^ref, :process, ^worker, {:ok, result}} ->
        {:ok, result}

      # Worker hit the memory ceiling: max_heap_size kills it with
      # `:killed`, the only exit we attribute to the limit.
      {:DOWN, ^ref, :process, ^worker, :killed} ->
        {:error, :memory_limit}

      # Anything else is `:result_too_large`, or an error in the script as
      # `{exception, stacktrace}`.
      {:DOWN, ^ref, :process, ^worker, reason} ->
        {:error, reason}
    after
      @timeout_ms ->
        # Also drops a message that arrived in the meantime.
        Process.demonitor(ref, [:flush])
        Process.exit(worker, :kill)
        {:error, :timeout}
    end
  end
end
```

This copies `lua` into the worker. A `%Lua{}` is [meant to stay in one
process](`m:Lua#module-keep-a-state-in-one-process`), so keep the state you pass
here freshly built, or build it inside the worker: a state that has run scripts
can grow many times larger in the copy.

Three details make this robust:

* **A timeout and a memory kill stay apart.** A timeout runs the `after`
  clause and reports `:timeout`; a memory kill arrives as `:killed` and
  reports `:memory_limit`. The tempting `Task.yield(task, @timeout_ms) ||
  Task.shutdown(task, :brutal_kill)` shape collapses the two: `brutal_kill`
  on a timeout also exits the worker with `:killed`, so a CPU-bound infinite
  loop would be mislabeled a memory limit.
* **`spawn_monitor`, not `spawn_link`.** With a link, killing the worker also
  sends an exit signal to the caller. Trapping exits only helps for as long as
  the trap is set, and the signal can arrive after it is removed.
* **`include_shared_binaries: true`** is what makes the memory ceiling
  actually work for the binary-allocation attacks. Large Lua strings
  become off-heap BEAM binaries; without this flag they are not counted
  toward `max_heap_size` and the kill never fires.

> #### max_heap_size is a backstop, not a precise fence {: .warning}
> The heap limit is checked at garbage-collection time, so a single
> enormous allocation can momentarily exceed it before the kill lands.
> The VM's built-in per-operation guards (above) are the deterministic
> defense; `max_heap_size` catches the accumulation cases they can't see.

## Putting it together

A typical configuration for running untrusted scripts combines all three
layers: the default sandbox, finite limits inside the VM, and a process wrapper
for time and memory. The numbers are starting values. Choose yours from the
largest script and reply you expect:

```elixir
lua =
  Lua.new(
    max_source_bytes: 32 * 1024,
    max_nesting_depth: 200,
    max_instructions: 100_000,
    max_call_depth: 200,
    max_string_bytes: 1024 * 1024,
    max_table_elements: 100_000,
    max_decode_nodes: 100_000
  )
  # Drop what a script prints, if you do not read it.
  |> Lua.set!([:print], fn _args -> [] end)

SafeLua.run(lua, untrusted_source)
```

The default sandbox closes the operating system, the filesystem and code
loading. The limits turn a script that asks for too much into an ordinary Lua
error. `SafeLua.run/2` sets a deadline, and adds a timeout and a heap limit for
the worker, so that a script stopped by either takes only the worker with it.

What this does not promise:

* **The memory of the node.** `@heap_words` is in words, 8 bytes each on a
  64-bit VM, so about 64 MB, large strings included. The BEAM
  [checks it when it collects](https://www.erlang.org/doc/apps/erts/erlang.html#process_flag/2),
  so one large library call can pass it first. It is a limit for each process:
  twenty jobs may use twenty times as much, and how many run at once is yours to
  decide.
* **The size of a reply.** `:max_decode_nodes` counts values, not bytes. One
  string can be used in many places of a reply, and writing it out repeats it.
* **Elapsed time.** `:max_instructions` counts work a script does, not seconds,
  and not the compiling of the source you hand to `Lua.eval!/2`, nor the
  collections `gc: :auto` makes on its own. A deadline is checked between steps. Only killing the process from outside is a hard limit.
* **Effects outside the worker.** What your functions did before a kill stays
  done.

If a script must not be able to take your application down, run it in a BEAM of
its own, as in the next section.

## One job under operating-system limits

Everything above runs inside your application's own BEAM. The heap limit is a
limit on one Erlang process, checked when the VM collects, so a single large
library call passes it first: with a limit of 200 MB, `string.reverse` of a
60 MB string reached 1.1 GB before the process was killed. It does not add up
several jobs either. If the operating system runs out of memory and kills the
BEAM, your application goes with it.

To stop that, give a job a BEAM of its own, in its own operating system process,
and limit that process. `:peer`, which comes with Erlang, starts one and talks
to it over the process's input and output, with no network involved. This needs
OTP 27 or newer and a Unix, and `LuaJob` has to be a module compiled into your
project, so that the new node can load it from disk.

```elixir
defmodule LuaJob do
  # What one reply may weigh, in bytes.
  @max_reply_bytes 1024 * 1024

  # Runs in the job's own BEAM, which runs nothing else. The script gets a
  # process to itself, so that the heap limit kills that one and leaves this
  # one to say so.
  def run(source, options) do
    {pid, ref} = spawn_monitor(fn -> exit({:done, eval(source, options)}) end)

    receive do
      {:DOWN, ^ref, :process, ^pid, {:done, reply}} -> reply
      {:DOWN, ^ref, :process, ^pid, :killed} -> {:error, :out_of_memory}
      {:DOWN, ^ref, :process, ^pid, _} -> {:error, :job_died}
    end
  end

  defp eval(source, options) do
    lua = Lua.set!(Lua.new(options), [:print], fn _ -> [] end)
    {results, _lua} = Lua.eval!(lua, source)

    if :erlang.external_size(results) <= @max_reply_bytes,
      do: {:ok, results},
      else: {:error, :reply_too_large}
  rescue
    error in [Lua.CompilerException, Lua.RuntimeException] ->
      {:error, :binary.copy(binary_slice(Exception.message(error), 0, 1_000))}
  end
end

defmodule JobNode do
  # CPU seconds for the job's operating system process, its start included.
  @cpu_seconds 10
  # Time to start the node, and then to run the script.
  @boot_ms 30_000
  @timeout_ms 5_000
  # The most one Erlang process in the job's node may hold.
  @heap_bytes 200 * 1024 * 1024
  # Linux only: the address space of the whole OS process. The BEAM reserves
  # a lot it never uses, so this is far above the memory it takes.
  @address_space_kb 4 * 1024 * 1024

  def run(source, options \\ []) do
    # A process of its own owns the node, so that a node which dies takes
    # only that process with it.
    {owner, ref} = spawn_monitor(fn -> exit({:job, job(source, options)}) end)

    receive do
      {:DOWN, ^ref, :process, ^owner, {:job, reply}} -> reply
      {:DOWN, ^ref, :process, ^owner, _} -> {:error, :job_died}
    end
  end

  defp job(source, options) do
    words = div(@heap_bytes, :erlang.system_info(:wordsize))

    {:ok, node, _name} =
      :peer.start_link(%{
        # Talks over the node's input and output: no network, no cookie.
        connection: :standard_io,
        exec: exec(),
        args:
          [~c"+S", ~c"1:1", ~c"+hmax", Integer.to_charlist(words), ~c"+hmaxib", ~c"true"] ++
            [~c"-pa" | :code.get_path()],
        env: [{~c"ERL_CRASH_DUMP_SECONDS", ~c"0"}],
        wait_boot: @boot_ms
      })

    try do
      {:ok, _} = :peer.call(node, :application, :ensure_all_started, [:elixir], @boot_ms)
      :peer.call(node, LuaJob, :run, [source, options], @timeout_ms)
    catch
      :exit, {:timeout, _} -> {:error, :timeout}
    after
      :peer.stop(node)
    end
  end

  # The shell sets the limits of the operating system, then becomes `erl`.
  defp exec do
    limits =
      case :os.type() do
        {:unix, :linux} -> "ulimit -t #{@cpu_seconds} && ulimit -v #{@address_space_kb}"
        {:unix, _} -> "ulimit -t #{@cpu_seconds}"
      end

    erl = String.to_charlist(System.find_executable("erl"))
    {~c"/bin/sh", [~c"-c", String.to_charlist(limits <> ~s( && exec "$0" "$@")), erl]}
  end
end
```

```elixir
[
  JobNode.run("return 1 + 1"),
  JobNode.run("while true do end", max_instructions: 1_000_000),
  JobNode.run("local t = {} while true do t[#t + 1] = string.rep('x', 100000) .. #t end")
]
#=> [
#=>   {:ok, [2]},
#=>   {:error, "Lua runtime error: instruction budget exceeded"},
#=>   {:error, :out_of_memory}
#=> ]
```

### What stops what

| A script which | is stopped by | and you get |
| --- | --- | --- |
| loops, with an instruction budget | the VM | `{:error, "... budget exceeded"}` |
| loops, without one | `@timeout_ms`, in your application | `{:error, :timeout}` |
| fills memory | `+hmax`, in the job's node | `{:error, :out_of_memory}` |
| is still running when your application cannot kill it | `ulimit -t`, the operating system | `{:error, :job_died}` |
| takes more memory than the system allows | the operating system | `{:error, :job_died}` |

`ulimit -t` counts seconds of CPU for the whole operating system process,
starting the node included. It is there in case your application cannot kill
the job itself, and with these numbers the clock comes first.

### Memory, system by system

`+hmax` works the same everywhere and has the same gap as in your own
application: it is checked late. The difference is what a late check costs. A
job which takes too much takes it from its own operating system process, which
you can limit:

* **Linux, `ulimit -v`.** This limits address space, which is not the same as
  memory: the BEAM reserves much more than it uses. With the 4 GB above and the
  heap limit taken away, a growing script died at about 1.6 GB of memory. With
  1 GB the node does not start at all. Treat it as a coarse ceiling.
* **Linux, a cgroup.** A container's memory limit (`docker run --memory`) or
  systemd's `MemoryMax=` counts memory itself. With the application and its job
  in one container limited to 1 GB, the kernel killed the job's node, and the
  application got `{:error, :job_died}`. The limit covers everything in the
  group, and the kernel chooses what to kill, usually the largest. To be sure
  it is never your application, give the jobs a group of their own.
* **macOS.** `ulimit -v` is refused ("Invalid argument"), so this recipe sets no
  operating system limit on memory there.

A container's CPU limit (`--cpus`) sets how fast a job runs, not how long: an
endless loop under it still ends only when something above stops it.

### What this does not give you

* **A security boundary.** The job's node runs as the same user as your
  application, sees the same files, and inherits its environment variables. The
  sandbox is what keeps a script away from them. This recipe separates memory
  and CPU, and nothing else.
* **A limit on the number of jobs.** Ten jobs may use ten times as much. Decide
  how many run at once, for example with a `Task.Supervisor` and
  `:max_children`.
* **Speed.** Every job starts a node. A trivial one took from under half a
  second to five seconds on a busy machine. It suits work someone can wait for,
  not every request.
* **Your functions.** The job's node has your compiled code but none of your
  running application: no repository, no processes, no configuration. Give a
  script its data as values, and act on what it returns.

The recipe was run on macOS, and on Linux (arm64) in a container. It has not
been tried in a release, where you have to check that there is an `erl`
executable to start and that `:code.get_path/0` leads to your modules. A systemd
unit and a separate cgroup for the jobs were not tried either.
