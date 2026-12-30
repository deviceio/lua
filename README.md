<p align="center">
  <img src="priv/logo.svg" alt="Lua.ex" width="96" height="96" />
</p>

<h1 align="center">Lua</h1>

[![Hex.pm](https://img.shields.io/hexpm/v/lua.svg)](https://hex.pm/packages/lua)
[![Documentation](https://img.shields.io/badge/documentation-gray)](https://hexdocs.pm/lua)
[![CI](https://github.com/deviceio/lua/actions/workflows/ci.yml/badge.svg)](https://github.com/deviceio/lua/actions/workflows/ci.yml)
[![License](https://img.shields.io/hexpm/l/lua.svg)](https://github.com/deviceio/lua/blob/main/LICENSE)

<!-- MDOC !-->

Embed a sandboxed Lua 5.3 scripting runtime in your Elixir application — no NIFs, no C, no Erlang runtime dependency.

`Lua` is a Lua 5.3 virtual machine implemented entirely in Elixir. The lexer,
parser, register-based VM, and standard library all run directly on the BEAM,
so there is nothing to compile and no foreign code in your release. It exists
to let you safely run untrusted scripts — AI-agent–authored code, game logic,
user-defined rules, configuration, plugins — with a small, idiomatic Elixir API
for passing data and functions across the boundary. Giving an AI agent a
sandboxed runtime where it can only call the Elixir functions you expose is a
primary use case. Scripts are sandboxed by default, errors carry source and
line information, and each `Lua` value is plain immutable Elixir state with no
shared mutable globals.

## Installation

Add `lua` to your dependencies in `mix.exs`:

```elixir
def deps do
  [
    {:lua, "~> 1.2.0"}
  ]
end
```

Upgrading from `0.4.0` or earlier? See the
[Migrating to 1.0](guides/migrating-to-1.0.md) guide.

## Quickstart

Evaluate Lua with `Lua.eval!/2`. It returns `{results, lua}` where `results`
is the list of returned values and `lua` is the updated state:

    iex> {[4], _lua} = Lua.eval!("return 2 + 2")

You can thread state across multiple evaluations, set globals from Elixir, and
read them back:

    iex> lua = Lua.set!(Lua.new(), [:name], "world")
    iex> {[greeting], _lua} = Lua.eval!(lua, ~S[return "hello, " .. name])
    iex> greeting
    "hello, world"

## Tour

### Error messages with source and line

Runtime errors raise `Lua.RuntimeException`, which carries the failing
`:source` and `:line` so you can report exactly where a script broke:

The `~LUA` sigil used below (and elsewhere in this tour) needs `import Lua`:

```elixir
import Lua

try do
  Lua.eval!(~LUA"""
  local x = 1
  error("something went wrong")
  """)
rescue
  e in Lua.RuntimeException ->
    e.line    # => 2
    e.source  # => "<eval>" (chunk name)

    #
    #   Lua runtime error: at <eval>:2:
    #
    #     runtime error: something went wrong
    Exception.message(e)
end
```

Lua-level error handling works too — `pcall` catches the error and returns it
as a value:

    iex> {[false, err], _lua} = Lua.eval!(~S[return pcall(function() error("nope") end)])
    iex> err =~ "nope"
    true

### Calling Elixir functions from Lua

The quickest way to expose an Elixir function is `Lua.set!/3`:

    iex> lua = Lua.set!(Lua.new(), [:sum], fn args -> [Enum.sum(args)] end)
    iex> {[10], _lua} = Lua.eval!(lua, "return sum(1, 2, 3, 4)")

For richer APIs, define a module with `use Lua.API` and the `deflua` macro,
then load it with `Lua.load_api/2`:

```elixir
defmodule MyAPI do
  use Lua.API

  deflua double(v), do: 2 * v
end

lua = Lua.new() |> Lua.load_api(MyAPI)

{[10], _lua} = Lua.eval!(lua, "return double(5)")
```

A function may return maps, lists and other Elixir data, which are encoded for
Lua. A returned list is the function's results, so wrap a list to return it as
one table. Structs choose what a script may see with `Lua.Encoder`:

```elixir
defmodule User do
  @derive {Lua.Encoder, only: [:name]}
  defstruct [:name, :password_hash]
end

defmodule UserAPI do
  use Lua.API

  deflua current_user, do: %User{name: "Ada", password_hash: "..."}
end

lua = Lua.new() |> Lua.load_api(UserAPI)

{["Ada", nil], _lua} =
  Lua.eval!(lua, "local u = current_user() return u.name, u.password_hash")
```

Arguments are not decoded for you: a table arrives as a reference, which
`Lua.decode!/2` turns into Elixir data, or `Lua.decode!/3` with `into:` into a
struct, list or map you name. See
[Getting values back](https://hexdocs.pm/lua/Lua.Encoder.html#module-getting-values-back).

### Infinity and NaN

The BEAM has no infinite or NaN floats, so Lua's are the atoms `:inf`,
`:neg_inf` and `:nan`, both inside the VM and on the Elixir side. `Lua.eval!/2`
and `Lua.decode!/2` return them, and `Lua.encode!/2`, `Lua.set!/3`, `deflua`
arguments and `deflua` return values take them as numbers.

```elixir
iex> {result, _lua} = Lua.eval!("return 1/0, -1/0, 1e308 * 10, math.type(0/0)")
iex> result
[:inf, :neg_inf, :inf, "float"]
```

> #### Do not compare these with `<` or `>` {: .warning}
>
> Elixir orders every atom above every number, so `:neg_inf > 100` is `true`.
> Match on the atoms before comparing a number that came from Lua. In the same
> way `is_number/1` is `false` for them, so a `deflua` clause guarded with it
> does not accept infinity or NaN.

```elixir
def clamp(:inf), do: 100
def clamp(:neg_inf), do: 0
def clamp(:nan), do: 0
def clamp(number) when is_number(number), do: number |> max(0) |> min(100)
```

### Userdata

Pass an arbitrary Elixir term across the boundary as a `{:userdata, term}`
tuple. It round-trips opaquely — Lua can hold the reference and hand it back,
but cannot inspect or dereference it:

    iex> lua = Lua.set!(Lua.new(), [:thing], {:userdata, %{secret: 42}})
    iex> {[{:userdata, %{secret: 42}}], _lua} = Lua.eval!(lua, "return thing")

### Sandboxing

`Lua.new/1` sandboxes dangerous stdlib paths by default, including
`os.execute`, `os.exit`, `os.getenv`, file I/O (`io.*`), `require`, `load`,
`dofile`, and every `debug` function but `debug.traceback` and `debug.getinfo`.
Calling a sandboxed function raises rather than touching the host:

```elixir
Lua.eval!(~S[os.execute("rm -rf /")])
# ** (Lua.RuntimeException) Lua runtime error: os.execute(_) is sandboxed
```

`Lua.Sandbox` changes what is allowed. Name a function the way a script spells
it, or a whole library as an atom:

    iex> lua = Lua.new(sandbox: Lua.Sandbox.allow("os.getenv"))
    iex> {[value], _lua} = Lua.eval!(lua, ~S[return os.getenv("HOME")])
    iex> is_binary(value)
    true

A sandbox is a plain value, so steps chain, and one sandbox serves many states:

```elixir
alias Lua.Sandbox

Sandbox.default() |> Sandbox.block("string.rep")  # raises when called
Sandbox.default() |> Sandbox.remove(:os)          # os is nil
Sandbox.require_from("priv/lua")                  # require, from this directory only
Sandbox.only([:base, :string, :table, :math])     # nothing else
Sandbox.trusted()                                 # everything
```

### Resource limits

Sandboxing controls *which* functions a script may call, but it does not stop
a script from spinning forever or recursing without bound. Two options on
`Lua.new/1` give you deterministic limits without wrapping each evaluation in a
host `Task` plus a wall-clock timeout. Both default to `:infinity` (no limit)
and raise catchable runtime errors, so `pcall` recovers from them in-band:

- `:max_call_depth` caps nested function-call depth; exceeding it raises
  `"stack overflow"`.
- `:max_instructions` caps the number of VM instructions a single evaluation may
  execute; exceeding it raises `"instruction budget exceeded"`.

```elixir
iex> lua = Lua.new(max_instructions: 1000)
iex> {[false, message], _lua} = Lua.eval!(lua, ~S[return pcall(function() while true do end end)])
iex> message =~ "instruction budget exceeded"
true
```

See the runnable [Sandboxing example](guides/examples/sandboxing.livemd), or
the [Security and sandboxing](guides/sandboxing.md) guide, for details.

To load modules from a directory or from your own store, or to use a
third-party Lua library, see
[`require` and third-party libraries](guides/require-and-libraries.md).

### Metatables and metamethods

Full metamethod dispatch is supported (`__index`, `__newindex`, `__call`,
arithmetic, comparison, length, concatenation, and `__tostring`), so idiomatic
Lua object patterns work as written:

    iex> {[result], _lua} = Lua.eval!(~LUA"""
    ...> local Vec = {}
    ...> Vec.__index = Vec
    ...> Vec.__add = function(a, b) return setmetatable({x = a.x + b.x}, Vec) end
    ...> local a = setmetatable({x = 1}, Vec)
    ...> local b = setmetatable({x = 2}, Vec)
    ...> return (a + b).x
    ...> """)
    iex> result
    3

## Where a state and its values may go

### References belong to one state

A reference to a table, userdata or function (what `decode: false`,
`Lua.encode!/2` and `deflua` arguments give you) belongs to the state that made
it and the states that come from that one. **Never pass a reference into another
state**, and that includes another fork: two calls made from the same `%Lua{}`
give two states which do not share what each makes afterwards.

A reference is little more than a number, and the other state does not reliably
reject it. There it can name a different table or userdata, one the script was
never given, which the script can then read and change. A function can read
another function's local variables. This holds however the reference gets
there: as an argument, with `Lua.set!/3`, or as a return value or error value
of one of your functions.

To move data, decode it in the state it came from and encode it again in the
target state:

    iex> {[ref], source} = Lua.eval!(Lua.new(), "return {name = 'Ada'}", decode: false)
    iex> data = source |> Lua.decode!(ref) |> Lua.Table.deep_cast()
    %{"name" => "Ada"}
    iex> {copy, target} = Lua.encode!(Lua.new(), data)
    iex> {_, target} = Lua.eval!(target, "function greet(user) return 'hello ' .. user.name end")
    iex> {:ok, [greeting], _target} = Lua.call_function(target, [:greet], [copy])
    iex> greeting
    "hello Ada"

Only data can move this way. Decoding leaves a function as a reference, and
leaves a `{:tref, id}` where a table refers back to itself, so take both out
before you encode the result elsewhere.

### Keep a state in one process

A `%Lua{}` is meant to stay in the process that owns it. Sending it in a
message, storing it in ETS or passing it to `Task.async/1` (in a variable the
function captures) copies all of it. Such a copy loses the sharing inside the
term, so it can be many times larger than the state: in one measurement, a state
of 2.9 MB holding one large function in many places became 1,076 MB. None of the
limits of `new/1` bounds this. Do not keep a state in `:persistent_term` either:
replacing or erasing an entry there makes the runtime scan every process.

Instead, keep the state in one process, such as a `GenServer`, and send that
process scripts and plain data:

    iex> setup = fn -> Lua.set!(Lua.new(), [:greeting], "hello") end
    iex> {:ok, server} = Agent.start_link(setup)
    iex> run = fn script -> Agent.get_and_update(server, &Lua.eval!(&1, script)) end
    iex> run.("count = (count or 0) + 1")
    []
    iex> run.("return greeting, count")
    ["hello", 1]

Or build a fresh state in each process from the same setup function:

    iex> setup = fn -> Lua.set!(Lua.new(), [:greeting], "hello") end
    iex> ["Ada", "Grace"]
    ...> |> Task.async_stream(fn name ->
    ...>   lua = Lua.set!(setup.(), [:name], name)
    ...>   {[reply], _lua} = Lua.eval!(lua, "return greeting .. ' ' .. name")
    ...>   reply
    ...> end)
    ...> |> Enum.map(fn {:ok, reply} -> reply end)
    ["hello Ada", "hello Grace"]

## Coverage and status

`Lua` targets Lua 5.3. The lexer, parser, register-based VM, value
encoding/decoding, varargs, multiple returns, `_G`/`_ENV`, metatables, the
string-pattern engine (`find`/`match`/`gmatch`/`gsub`), and the `string`,
`table`, `math`, `os`, `utf8`, and `debug` standard libraries are implemented.

As a sandboxed *embedded* VM, some standalone-interpreter behavior is a
deliberate non-goal rather than a missing feature:

- **Standalone interpreter / `os.execute`** — there is no shell-out to the host.
- **Host filesystem access is deny-by-default** — `Lua` does not read your
  host filesystem unless you opt in. The `io.*` library and `require`/`dofile`
  are sandboxed by default and raise rather than touching disk, so out of the
  box there is no host-OS file or module resolution. Scripts can be given
  [files of their own](guides/files.md), held in memory. When you *want* more, you
  enable it explicitly: `Lua.set_lua_paths/2` names the only places `require`
  may read modules from (a script cannot widen them by assigning
  `package.path`), and `Lua.load_file!/2` loads a Lua file from the host.
- **Coroutines**, **`__gc` finalizers**, and the **full
  `debug` library** (most of what there is of it is sandboxed by default). Garbage collection is opt-in (`Lua.new(gc: :auto)`, or
  `Lua.gc/2` by hand), and weak tables (`__mode`) are cleared by its full
  collections. `collectgarbage()` inside a script does nothing unless the state
  collects automatically.

For the live Lua 5.3 official test-suite pass count and the rationale behind
each deferral, see the
[`ROADMAP.md`](https://github.com/deviceio/lua/blob/main/ROADMAP.md).

## Examples

End-to-end, runnable [Livebook](https://livebook.dev) notebooks live in
[`guides/examples/`](https://github.com/deviceio/lua/tree/main/guides/examples).
Open any of them in Livebook, or read them rendered under **Examples** on
[HexDocs](https://hexdocs.pm/lua):

- [`quickstart.livemd`](https://github.com/deviceio/lua/blob/main/guides/examples/quickstart.livemd) — eval some Lua and get the result.
- [`userdata.livemd`](https://github.com/deviceio/lua/blob/main/guides/examples/userdata.livemd) — pass an Elixir struct as userdata and call methods on it from Lua.
- [`custom_stdlib.livemd`](https://github.com/deviceio/lua/blob/main/guides/examples/custom_stdlib.livemd) — add an Elixir-defined function to the state and call it from Lua.
- [`sandboxing.livemd`](https://github.com/deviceio/lua/blob/main/guides/examples/sandboxing.livemd) — the default sandbox plus allowing specific `os.*` ops explicitly.
- [`chunks.livemd`](https://github.com/deviceio/lua/blob/main/guides/examples/chunks.livemd) — compile once, eval many times.
- [`error_handling.livemd`](https://github.com/deviceio/lua/blob/main/guides/examples/error_handling.livemd) — `pcall`, structured exception fields, source/line attribution.

## Documentation

- Full API reference on [HexDocs](https://hexdocs.pm/lua).
- The [Working with Lua](guides/working-with-lua.livemd) guide is a Livebook
  walkthrough of the embedding patterns.
- The [`~LUA` sigil and Mix tasks](https://github.com/deviceio/lua/blob/main/guides/mix_tasks.md)
  guide covers compile-time validation and tooling.
- The [Security and sandboxing](guides/sandboxing.md) guide covers the sandbox,
  allocation guards, recursion limits, and bounding CPU and memory.
- The [Running untrusted scripts](guides/untrusted-scripts.md) guide builds a
  host for many tenants, up to
  [one process for each tenant](guides/untrusted-scripts.md#one-process-for-each-tenant)
  with a deadline for the whole request.
- The [`require` and third-party libraries](guides/require-and-libraries.md)
  guide covers modules on disk or in your own store, and using pure-Lua
  libraries.

> #### Lua the Elixir library vs Lua the language {: .info}
> When referring to this library, `Lua` is stylized as a link. References to
> Lua the language are in plaintext and not linked.

## Security and sandboxing

`Lua` is built to run untrusted scripts. By default, `Lua.new/1` installs
a sandbox that blocks the dangerous standard-library paths (`io`, `file`,
`os.execute`/`exit`/`getenv`, `package`, `require`, `load`, …), and the VM
guards against allocation-bomb denial-of-service by refusing oversized
`string.rep`, `table.unpack`/`concat`/`move`, and string concatenations
before they allocate.

```elixir
# os.exit is sandboxed by default — calling it raises (catchable)
iex> {[false, message], _} = Lua.eval!(Lua.new(), "return pcall(os.exit)")
iex> message =~ "sandboxed"
true
```

Capability sandboxing (`Lua.Sandbox`, `Lua.sandbox/2`),
recursion limits (`:max_call_depth`), the built-in allocation guards, and
the host-level pattern for bounding CPU time and total memory are all
covered in the [Security and sandboxing](guides/sandboxing.md) guide.

## Compatibility and credits

`Lua` started as an ergonomic Elixir wrapper around Robert Virding's
[Luerl](https://github.com/rvirding/luerl) project. As of `1.0.0` it is a full
Elixir-native reimplementation of the Lua 5.3 lexer, parser, and virtual
machine, with a public API designed to feel idiomatic from Elixir.

Compared to Luerl: `Lua` is pure Elixir with no shared mutable state (each
`Lua` value is plain immutable state you thread explicitly), ships richer error
messages with source and line attribution, and benchmarks competitively.
Luerl deserves credit as the prior art that made this possible — its design
informed many decisions in the new VM, and we benchmark against it.

## License

Released under the Apache-2.0 license. See
[`LICENSE`](https://github.com/deviceio/lua/blob/main/LICENSE).
