# Security and sandboxing

`Lua` is designed to run untrusted scripts, but running untrusted code
safely takes more than calling `Lua.eval!/2`. There are three layers to
think about, from "what a script is allowed to *do*" down to "how much it
is allowed to *consume*":

1. **Capability sandboxing** — which standard-library functions the
   script can call (filesystem, OS, module loading, …).
2. **Resource limits** — bounds on a single script's allocations and
   recursion, enforced inside the VM.
3. **Host-level isolation** — wall-clock time and total memory, which the
   VM cannot enforce on its own and which are *your* responsibility.

This guide covers all three.

## Capability sandboxing

### The default deny-list

`Lua.new/1` installs a sandbox by default. A sandboxed path is replaced
with a function that raises when called, so the script can still *refer*
to it but cannot *use* it. The defaults block the dangerous corners of
the standard library:

* **Filesystem / IO** — the whole `io` table (`io.open`, `io.read`,
  `io.write`, `io.lines`, `io.popen`, …) and `file`
* **Operating system** — `os.execute`, `os.exit`, `os.getenv`,
  `os.remove`, `os.rename`, `os.tmpname`
* **Code loading** — `package`, `require`, `load`, `loadfile`,
  `loadstring`, `dofile`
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

### Adding to the sandbox

Pass `:sandboxed` to replace the default list with your own set of paths.
This is an *allow-by-default* model: anything not listed stays callable.

```elixir
# Block string.rep specifically, on top of nothing else
lua = Lua.new(sandboxed: [[:string, :rep]])
```

### Removing from the sandbox

If you want the defaults *minus* a few entries, use `:exclude` to punch
holes in the default deny-list rather than re-listing everything.

```elixir
# Keep all the defaults, but allow `require`
lua = Lua.new(exclude: [[:require], [:package]])
```

`:exclude` matches the entries of the deny-list path for path. A library that
is listed one function at a time, such as `debug` or `io`, is opened one
function at a time: `exclude: [[:debug]]` allows nothing.

To disable capability sandboxing entirely (for trusted code only), pass
an empty list:

```elixir
lua = Lua.new(sandboxed: [])
```

### Which files `require` can read

Allowing `require` does not give a script the filesystem. `require` reads files
only from the patterns the host set with `Lua.set_lua_paths/2`, and with none
set it reads no file at all:

```elixir
lua =
  Lua.new(exclude: [[:require], [:package]])
  |> Lua.set_lua_paths(["priv/lua/?.lua"])
```

`package.path` shows a script those patterns. Assigning it, `package.cpath` or
the whole `package` table is accepted and has no effect on where `require`
looks. A module name cannot contain `/`, `\` or a NUL byte, or have an empty
part between dots, so it cannot lead out of the directory a pattern names.
Symlinks inside that directory are followed.

Every file a pattern can match is one a script can run, and a parse error in it
quotes its lines back to the script. Point the patterns at directories that hold
only the modules you mean to share, and that nothing untrusted can write to.

The other loaders are governed by the sandbox list on their own: excluding
`require` does not allow `load`, `loadfile`, `dofile` or any `io` or `os`
function.

### Sandboxing a single path

`Lua.sandbox/2` sandboxes one path on an existing VM, which is handy when
building a configuration up in stages:

```elixir
lua =
  Lua.new(sandboxed: [])
  |> Lua.sandbox([:os, :exit])
  |> Lua.sandbox([:os, :execute])
```

### The `debug` library

The `debug` functions reach inside other functions and tables. With
`debug.getupvalue` and `debug.setupvalue` a script reads and replaces the
variables a function captured, including its `_ENV`, and with
`debug.getmetatable` and `debug.setmetatable` it reads and removes a metatable
locked with `__metatable`. So the default sandbox leaves only
`debug.traceback` and `debug.getinfo`.

A host whose own scripts need one of the others names it:

```elixir
lua = Lua.new(exclude: [[:debug, :getmetatable], [:debug, :setmetatable]])
```

Give these only to scripts you trust with everything in the state.

A `:sandboxed` list of your own replaces the default, so it closes only the
`debug` functions you write in it.

## What the sandbox does not protect

The sandbox decides which functions a script can call. It does not wall off the
Lua code you run in the same state from the script you run after it: the two
share tables, and your functions run on the values the script passes them.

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

## Limiting wall-clock time and total memory

Two limits still live outside the VM: real elapsed time and the host
process's total memory. `:max_instructions` bounds work rather than
seconds, and the VM does **not** cap the host process's memory — a script
can still accumulate memory in ways the per-operation guards don't catch
(for example, growing a table in a loop). These limits have to be enforced
by the BEAM, around the call.

A state you keep and run many scripts on also holds on to everything they
allocated. `Lua.new(gc: :auto)` frees what is no longer reachable between calls
(see `Lua.new/1` for the rule about references your Elixir code holds). It does
not limit memory inside a single evaluation, so it replaces none of the above.

Run untrusted scripts in a **separate, monitored process** with both a
timeout and a heap ceiling. The key is to keep the wall-clock timeout and
the memory kill on **separate `receive` arms** so the two failure modes
stay distinguishable:

```elixir
defmodule SafeLua do
  # ~64 MB, in heap words (8 bytes/word on a 64-bit VM).
  @heap_words 8_000_000
  @timeout_ms 1_000

  def run(lua, source) do
    parent = self()

    # Trap exits so the worker dying — whether it finishes, is killed by
    # the memory ceiling, or we tear it down on timeout — arrives as a
    # message instead of crashing the caller. Restore the flag afterwards.
    prev_trap = Process.flag(:trap_exit, true)

    worker =
      spawn_link(fn ->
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

        send(parent, {:result, Lua.eval!(lua, source)})
      end)

    try do
      receive do
        {:result, {result, _lua}} ->
          {:ok, result}

        # Worker hit the memory ceiling: max_heap_size kills it with
        # `:killed`, the only abnormal exit we attribute to the limit.
        {:EXIT, ^worker, :killed} ->
          {:error, :memory_limit}

        # Any other abnormal worker exit is an unrelated crash.
        {:EXIT, ^worker, reason} ->
          {:error, reason}
      after
        @timeout_ms ->
          Process.exit(worker, :kill)
          {:error, :timeout}
      end
    after
      Process.flag(:trap_exit, prev_trap)
    end
  end
end
```

Two details make this robust:

* **Separate `receive` arms for timeout and `:killed`.** A wall-clock
  timeout fires the `after` clause and reports `:timeout`; a memory kill
  arrives as `{:EXIT, worker, :killed}` and reports `:memory_limit`. The
  tempting `Task.yield(task, @timeout_ms) || Task.shutdown(task,
  :brutal_kill)` shape collapses the two: `brutal_kill` on a timeout also
  exits the worker with `:killed`, so a CPU-bound infinite loop would be
  mislabeled a memory limit.
* **`trap_exit` + `spawn_link`** turns the worker's exit into a message
  the caller can match on, instead of letting the kill propagate and
  crash the caller. Restoring the previous `trap_exit` flag in the
  `after` block leaves the caller's state untouched.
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
layers — the default sandbox, the in-VM recursion and instruction bounds,
and a process wrapper for time and memory:

```elixir
lua = Lua.new(max_call_depth: 200, max_instructions: 10_000_000)

SafeLua.run(lua, untrusted_source)
```

The default sandbox blocks the OS/filesystem/loader surface, the built-in
guards turn allocation bombs into catchable errors, `:max_call_depth`
bounds recursion, `:max_instructions` bounds CPU work deterministically
inside the VM, and `SafeLua.run/2` adds a wall-clock timeout and a total
memory ceiling — with the host process surviving every one of those
failures.
