# Running untrusted scripts

This guide is for an Elixir application that runs scripts written by someone
else, such as a customer or an AI agent, inside a process that lives a long
time. It covers what a script can reach, what it can spend, how to keep the
memory flat, how to watch it, how to pass data, and what still needs a process
of its own.

[Security and sandboxing](sandboxing.md) has the detail behind much of it.

The short examples show one thing at a time, with limits left at their defaults.
For a script you do not trust, start from `Tenant` below, which sets them all.

One example runs through the guide. Each tenant has a handler script and a
`%Lua{}` of its own. A `GenServer` keeps the states and runs the tenant's
handler on every event, thousands of times. Here is a handler. It counts the
events of each user, and reports the large ones:

```elixir
# script
tenant_script = """
seen = {}

function handle(event)
  seen[event.user] = (seen[event.user] or 0) + 1

  if host and event.total > 100 then
    host.notify({user = event.user, total = event.total})
  end

  return {user = event.user, count = seen[event.user]}
end
"""
```

## What a script can reach

A script sees the Lua standard library, minus what the sandbox closes, plus
what you add. `Lua.new/0` closes the `io` library, the `os` functions that
touch the machine, `require`, `package`, `load`, `dofile`, and most of
`debug`. A closed function raises when it is called. To let a script work with
files without giving it your disk, see [Giving scripts files](files.md).

```elixir
# default sandbox
{refused, _lua} =
  Lua.eval!(Lua.new(), """
  local ok, message = pcall(os.getenv, "HOME")
  return ok, message
  """)

refused
#=> [false, "Lua runtime error: os.getenv(_) is sandboxed"]
```

`Lua.Sandbox` builds another selection. `default/0` is the one above. `none/0`
allows nothing, `only/1` allows what you name, and `trusted/0` allows
everything. Never use `trusted/0` for a script you did not write. Start narrow
and add one function at a time:

```elixir
# narrow sandbox
alias Lua.Sandbox

sandbox = Sandbox.only([:base, :string, :table, :math]) |> Sandbox.allow("os.time")

{results, _lua} =
  Lua.eval!(Lua.new(sandbox: sandbox), "return type(os.time()), pcall(os.clock)")

results
#=> ["number", false, "Lua runtime error: os.clock() is sandboxed"]
```

To let a script `require` modules that you ship, use
`Lua.Sandbox.require_from/2`. It allows `require` and nothing else new, and
reads only from the directories you name. `package.path` cannot widen them.
`script_dir` here is a directory of yours:

```elixir
# require from
lua = Lua.new(sandbox: Lua.Sandbox.require_from(script_dir))

{[greeting], _lua} = Lua.eval!(lua, "return require('greet').hello('Ada')")

greeting
#=> "hello Ada"
```

`require` and [libraries](require-and-libraries.md) have their own guide.

`print` is allowed by default, and writes to your application's standard
output. Replace it if a script should not be able to fill your logs:

```elixir
# print
lua = Lua.set!(Lua.new(), [:print], fn _args -> [] end)

{[], _lua} = Lua.eval!(lua, "print('dropped')")
```

The sandbox says nothing about what your own functions do, or about what two
pieces of Lua code in one state can do to each other. Give each tenant its own
state. See
[What the sandbox does not protect](sandboxing.md#what-the-sandbox-does-not-protect).

## What a script can spend

Most limits are options of `Lua.new/1`. Several are off unless you set them:

| Limit | Default | Bounds |
| :---- | :------ | :----- |
| `:max_instructions` | no limit | work in one call |
| `Lua.set_deadline/2` | no deadline | time one call may take |
| `:max_call_depth` | no limit | recursion |
| `:max_string_bytes` | 256 MiB | the size of one string |
| `:max_table_elements` | 1,000,000 | what one library call reads or writes in a table |
| `:max_decode_nodes` | 5,000,000 | what `Lua.decode!/2` builds from one value |
| `:max_nesting_depth` | 200 | nesting of the source the parser accepts |
| `:max_source_bytes` | no limit | the size of the source Lua compiles |

`:max_source_bytes` refuses longer source before it is compiled. `Tenant` below
checks `byte_size/1` itself, to return an error of its own. Compiling the source
you hand to `Lua.eval!/2` or `Lua.load_chunk!/2` is not charged to the
instruction budget, and the deadline does not stop it. Source that a running
script compiles, with `load` or `require`, is charged to the budget.

Here are the limits of the example, and the two functions that run a tenant's
code. Choose the numbers from the largest script and event you expect:

```elixir
# tenant
defmodule Tenant do
  @max_source_bytes 32 * 1024
  @deadline_ms 1_000
  # What one reply may take to copy, in words of 8 bytes.
  @max_reply_words 1_000_000

  # Errors a script gets for asking for something too big.
  @size_limits [
    "resulting string too large",
    "stack overflow",
    "string slice too long",
    "too many results",
    "too many results to unpack"
  ]

  @options [
    max_source_bytes: @max_source_bytes,
    max_instructions: 100_000,
    max_call_depth: 200,
    max_string_bytes: 1024 * 1024,
    max_table_elements: 100_000,
    max_decode_nodes: 100_000,
    max_nesting_depth: 200,
    gc: :auto
  ]

  def new(options \\ []), do: Lua.new(Keyword.merge(@options, options))

  def load(lua, source, deadline_ms \\ @deadline_ms)

  def load(_lua, source, _deadline_ms) when byte_size(source) > @max_source_bytes do
    {:error, :source_too_large}
  end

  def load(lua, source, deadline_ms) do
    lua = Lua.set_deadline(lua, deadline_ms)
    {_results, lua} = Lua.eval!(lua, source, source: "handler")
    {:ok, lua}
  rescue
    error in [Lua.CompilerException, Lua.RuntimeException] -> {:error, error}
  end

  # Returns the reply and the state to keep.
  def call(lua, event, deadline_ms \\ @deadline_ms) do
    lua = Lua.set_deadline(lua, deadline_ms)

    case Lua.call_function(lua, [:handle], [event]) do
      {:ok, results, lua} -> {decode(lua, results), lua}
      {:error, error, lua} -> {{:error, reason(error, lua), Exception.message(error)}, lua}
    end
  end

  defp decode(lua, results) do
    # One call, so that `:max_decode_nodes` covers the whole reply.
    reply = lua |> Lua.decode_list!(results) |> Enum.map(&cast/1)

    # A function is one node, and all of its code in every copy.
    if :erts_debug.flat_size(reply) <= @max_reply_words,
      do: {:ok, reply},
      else: {:error, :bad_result, "reply too large"}
  rescue
    error in Lua.RuntimeException -> {:error, :bad_result, Exception.message(error)}
  end

  defp cast(table) when is_list(table), do: Lua.Table.deep_cast(table)
  defp cast(other), do: other

  defp reason(error, lua) do
    cond do
      Lua.deadline(lua) == 0 -> :out_of_time
      error.value == "instruction budget exceeded" -> :out_of_instructions
      error.value in @size_limits -> :too_big
      true -> :script_error
    end
  end
end
```

`Tenant.call` sets the deadline before every call, because a deadline that has
passed stays passed until you set a new one. The instruction budget needs no
reset: each `Lua.call_function/3` from the host starts with a full one.

The deadline is the backstop, for time that the instruction budget does not
count. A script that only loops should be stopped by the budget, which the
example's loop spends in a few milliseconds. So set the deadline well above the
time an honest call takes. A busy machine can stall a call for a while, and a
deadline close to the real cost then reports `:out_of_time` for a script that
should have had another answer.

A deadline is checked between steps, so a single long step can pass it by
seconds. Only killing the process from outside is a hard limit.

`Tenant` decodes a reply with one call to `Lua.decode_list!/2`, so
`:max_decode_nodes` covers all the results together, not each one. Automatic
decoding, as in `Lua.eval!/2`, already works this way. The limit counts values,
not bytes: one string or function can be used in many places of a reply, and a
copy sent to another process repeats it. So `Tenant` also checks the size of
the copy, with `:erts_debug.flat_size`, which is not a documented part of OTP.
That size leaves out large strings, which processes share until one of them
writes them out.

`Lua.call_function/3` does not raise when the script fails. It returns the
error and the state, with the writes the script made before it failed.
`Lua.eval/3` does the same for a whole script. Keep that state:

```elixir
# wrong or out of budget
{:ok, lua} = Tenant.load(Tenant.new(), tenant_script)

{{:ok, [%{"count" => 1}]}, lua} = Tenant.call(lua, %{user: "ada", total: 30})

# The event has no user, so the script is wrong.
{{:error, :script_error, wrong}, lua} = Tenant.call(lua, %{total: 30})

{:ok, looping} = Tenant.load(Tenant.new(), "function handle() while true do end end")
{{:error, :out_of_instructions, spent}, _looping} = Tenant.call(looping, %{})

{:error, :source_too_large} = Tenant.load(Tenant.new(), String.duplicate(" ", 100_000))

deeply_nested = "return " <> String.duplicate("(", 500) <> "1" <> String.duplicate(")", 500)
{:error, %Lua.CompilerException{}} = Tenant.load(Tenant.new(), deeply_nested)

{wrong, spent}
#=> {"Lua runtime error: table index is nil", "Lua runtime error: instruction budget exceeded"}
```

### The script wrong, or out of room

Both arrive as a `Lua.RuntimeException`. A limit error has the same `:kind` as
the script's own `error()`, so the kind does not tell them apart. What you can
use:

* **Time.** `Lua.deadline/1` on the returned state is `0` once the deadline has
  passed. A script cannot fake this.
* **Everything else.** For a limit, the `:value` of the exception is a fixed
  text, the same one the script's `pcall` gets: `instruction budget exceeded`,
  `deadline exceeded`, or one of the texts in `@size_limits`. A script can raise the same text with
  `error("instruction budget exceeded", 0)`. So use it to count and to log, and
  treat both answers as the tenant's failure.

Errors from a few library functions, such as `range too large`, come as
argument errors. The example counts them as `:script_error`.

A script can catch every one of these with `pcall`:

```elixir
# caught by the script
{:ok, lua} =
  Tenant.load(Tenant.new(), """
  function handle()
    local ok, message = pcall(function() while true do end end)
    return ok, message
  end
  """)

{reply, _lua} = Tenant.call(lua, %{})

reply
#=> {:ok, [false, "instruction budget exceeded"]}
```

Catching it does not buy more work. The next loop turn or function call after
an exhausted budget or a passed deadline raises again. A script can still
return a value in between, so a call that succeeds may have hit a limit.

### Building strings

A script pays for the strings it builds, one instruction for each 16 bytes:
with `..`, and with library calls such as `string.rep`, `string.format` or
`table.concat`. A budget of `B` instructions therefore builds less than
`16 * B` bytes in one call, plus at most 63 bytes for each `..` it runs, 15
for each library call and 256 for each error it catches. With the 100,000 of the example that is about 1.6 MB,
and a few megabytes more for a loop of short strings. A `..` result under 64
bytes costs nothing extra.

`..` is charged for the whole result, not only what it appends. Building a
string by appending to it in a loop costs the square of its length: 1,000
appends of 10 bytes build 5 MB, about 310,000 instructions. Collect the pieces
in a table and join them once with `table.concat`, or raise
`:max_instructions`.

### What these limits do not count

* **The size of a table.** `:max_table_elements` limits library calls. A loop
  of `t[i] = i` grows a table past it, up to the instruction budget.
* **Your functions.** Neither the budget nor the deadline interrupts Elixir
  code that is already running.
* **The total.** No option bounds the memory of a state.

Only a process limit bounds memory. See
[When you still need a process](#when-you-still-need-a-process).

## Memory over time

A state that keeps running code keeps every table it ever made until it is
collected. `Tenant` sets `gc: :auto`, which collects by itself, between calls
and while a script runs. Now the states can live in a `GenServer`:

```elixir
# server
defmodule Tenants do
  use GenServer

  def start_link(options \\ []), do: GenServer.start_link(__MODULE__, options)
  def add(server, tenant, source), do: GenServer.call(server, {:add, tenant, source})
  def event(server, tenant, event), do: GenServer.call(server, {:event, tenant, event})

  @impl GenServer
  def init(options) do
    {:ok,
     %{
       # Runs a tenant's code. Gets the state and a function of the state.
       runner: Keyword.get(options, :runner, fn lua, fun -> fun.(lua) end),
       new: Keyword.get(options, :new, &Tenant.new/0),
       states: %{}
     }}
  end

  @impl GenServer
  def handle_call({:add, tenant, source}, _from, server) do
    Logger.metadata(tenant: tenant)

    case server.runner.(server.new.(), &load(&1, source)) do
      {:ok, lua} -> {:reply, :ok, put_in(server.states[tenant], lua)}
      {error, _lua} -> {:reply, error, server}
    end
  end

  def handle_call({:event, tenant, event}, _from, server) do
    Logger.metadata(tenant: tenant)

    case server.states do
      %{^tenant => lua} ->
        {reply, lua} = server.runner.(lua, &Tenant.call(&1, event))
        {:reply, reply, put_in(server.states[tenant], lua)}

      _ ->
        {:reply, {:error, :unknown_tenant}, server}
    end
  end

  # Loading runs the script's top level, so it goes through the runner too.
  defp load(lua, source) do
    case Tenant.load(lua, source) do
      {:ok, lua} -> {:ok, lua}
      error -> {error, lua}
    end
  end
end
```

```elixir
# many events
{:ok, server} = Tenants.start_link()
:ok = Tenants.add(server, "acme", tenant_script)

replies =
  for _ <- 1..2_000 do
    Tenants.event(server, "acme", %{user: "ada", total: 30})
  end

List.last(replies)
#=> {:ok, [%{"count" => 2000, "user" => "ada"}]}
```

One server runs one event at a time, so a slow tenant delays the others. If that
matters, give [each tenant a process of its own](#one-process-for-each-tenant).

Two options say how often to collect:

* `:gc_minor_after` (default 1,000) is how many new tables, closure variables
  and userdata make a collection worth running. A higher number collects less
  often and holds more garbage in between.
* `:gc_major_pause` (default 200) is a percentage. A full collection runs when
  the heap reaches this share of what survived the last one.

`Lua.gc/2` collects when you say so, for a state left at `gc: :manual`.

### When a collection runs

Under `gc: :auto` there are two moments:

* **Between calls.** When `eval!/3`, `call_function/3` or `call_function!/3`
  hands the state back and no other Lua is running on it.
* **While a script runs.** A loop collects what was made since it was entered,
  so one long call does not hold everything it allocates until it returns.
  Everything your Elixir code held before the call is left alone.

A minor collection looks at what was made since the last collection. It is due
after `:gc_minor_after` new objects; during a script it can wait longer, when
there is much else to read. A full (major) collection follows once the heap
reaches `:gc_major_pause` percent of what survived the last full one. One made
while a script runs still keeps what was there before its loop.

Not all garbage can be freed in the middle of a script. What many short
`pcall` or metamethod calls leave behind waits for the loop around them. What
`table.unpack` reads through `__index`, or a deep recursion through `pcall`
makes, waits until the library function returns.

A script can ask for a collection with `collectgarbage()`, which costs it one
instruction of `:max_instructions` for every object on the heap. It cannot
stop the collector: `"stop"`, `"restart"`, `"setpause"` and `"setstepmul"` are
accepted and do nothing. On a `gc: :manual` state `collectgarbage()` does
nothing at all.

Inside one of your functions, everything it holds stays valid until it returns:
its arguments, what it read or made, and what the calls it made returned or
raised. An automatic collection frees none of these. `Lua.gc/2`, if you call it
there, can free what was made during that function.

### What it costs and saves

One state renders 1,000 rows (about 3,000 short-lived tables) per call, 200
times. A session is those 200 calls on a new state. Times and allocation are
medians from [Benchee](https://hexdocs.pm/benchee), on an Apple M4 with OTP 27
and Elixir 1.19:

| Per session | `gc: :manual`, never collected | `gc: :auto` |
| --- | --- | --- |
| Time, with Benchee's deviation | 5.15 s ±2.3% | 1.11 s ±1.0% |
| Time divided by the 200 calls | 26 ms | 5.5 ms |
| Memory allocated while it runs | 3.29 GB | 3.36 GB |
| State held after it | 319 MB | 0.04 MB |

The last row is not a Benchee figure. The script measures it separately, as
`:erts_debug.flat_size` of the VM state the last call returned, in bytes
(1 MB is 1,000,000 bytes; Benchee's GB is 1024³ bytes). Collecting does not
make a script allocate less. It keeps what was allocated from staying.

Collecting is not free. A session whose every call runs on the same new state,
so that nothing piles up, takes 0.93 s, and `gc: :auto` added about a fifth to
that. One evaluation that renders 200 times took 1.13 s with `gc: :auto` and
5.24 s without; measured the same way as the state above, it held at most 3.2 MB
and 319 MB between renders.

A large live heap costs more, because a collection reads more than the new
objects. `Lua.gc/2` gives one measurement where 300,000 live closures took a
call from 0.15 ms to 20 ms. Measure with your own scripts. The script behind
the table is `benchmarks/gc_memory.exs`.

A collection runs in the calling process. Nothing bounds how long it takes, and
`:max_instructions` does not count an automatic one. It also needs memory of its
own, which matters under a heap limit.

Garbage is what the script can no longer reach. A table it keeps in a global,
such as `seen` above, stays. A script that adds a new key on every event grows
its state, and only your own limit stops that.

### Holding a reference

The example calls `handle` by name and decodes the results at once, so it holds
nothing that a collection could free. If your code keeps a reference to a table,
function or userdata, from `decode: false` or `Lua.encode!/2`, these are the
rules that `Lua.gc/2` states. A *call* is anything that runs Lua.

1. A reference you hold when a call begins is valid until that call returns,
   including inside its callbacks. What a call returns is valid when you get it.
2. After that, it stays valid only if Lua can still reach it, or it is in
   private storage, or you pass it to `Lua.gc/2` in `:keep`. `:keep` covers only
   that one collection. An automatic collection takes no `:keep`, so with
   `gc: :auto`, store what you want to keep. `Lua.gc/2` is not a call in this
   sense, and may free at once what this rule does not protect.
3. A collection never reuses an id. Reading or writing a freed table, and
   reading freed userdata or a freed function's captured variables, raise. So
   does calling a freed `string.gmatch` iterator under `gc: :auto`; on a
   `:manual` state it reports no more matches. Not every use is checked, so do
   not count on an error.
4. Older copies of a state keep working. A reference means something only with
   the state it came from, or one derived from it (see
   [References stay with their state](#references-stay-with-their-state)).
5. A callback must return the state it was given, or one derived from it.

```elixir
# keep
{[config], lua} = Lua.eval!(Lua.new(), "return {name = 'Ada'}", decode: false)

lua = Lua.gc(lua, mode: :major, keep: [config])

Lua.decode!(lua, config)
#=> [{"name", "Ada"}]
```

A script can make a table weak with a `__mode` metatable field, for example for
a cache that must not keep its entries alive. Under `gc: :auto` full collections
remove the entries, as does `Lua.gc/2` with `mode: :major`; with collection off
`__mode` has no effect. `Lua.gc/2` lists the rules. Finalizers are not
supported: a `__gc` metamethod is never called.

## References stay with their state

**Never pass a table, userdata or function reference from one state into
another.** With one state per tenant this is what keeps tenants apart, and it
also holds between two forks: two calls made from the same base `%Lua{}`, as when
every request starts from one prepared state.

A reference is little more than a number. A function that captured variables,
or a `gmatch` iterator, raises in a state which has nothing under the same id
(the iterator only under `gc: :auto`). Otherwise the reference is not rejected:
it can name a table or userdata the script was never given, which the script can
read and change, and a function can read another function's local variables.
This applies to arguments, `Lua.set!/3`, `Lua.encode!/2`, and to what your
functions return, errors included.

Cache data, not references. Decode a result in the state that made it, and let
each state encode its own copy:

```elixir
# between states
{[ref], source} = Lua.eval!(Lua.new(), "return {name = 'Ada'}", decode: false)
data = source |> Lua.decode!(ref) |> Lua.Table.deep_cast()

target = Lua.set!(Lua.new(), [:user], data)
{result, _target} = Lua.eval!(target, "return user.name")

result
#=> ["Ada"]
```

Decoding does not turn a function into data, nor a table's reference to itself.
Take those out before you pass the result on. See
[References belong to one state](`m:Lua#module-references-belong-to-one-state`).

## Watching it

The library emits telemetry for the collector only: `[:lua, :gc, :start]`,
`:stop` and `:exception`. Each collection pass is one span. The `:stop`
measurements include `:duration`, `:freed` and `:heap_after`, and the sizes are
numbers of objects, not bytes. `Lua.gc/2` lists them all.

The events do not say which tenant was collected. A handler runs in the process
that is collecting, so it can read that process's `Logger` metadata, which
`Tenants` sets:

```elixir
# telemetry
defmodule GCStats do
  def attach(table) do
    :telemetry.attach({__MODULE__, table}, [:lua, :gc, :stop], &__MODULE__.handle/4, table)
  end

  def handle(_event, %{freed: freed}, _metadata, table) do
    tenant = Logger.metadata()[:tenant]
    :ets.update_counter(table, tenant, [{2, 1}, {3, freed}], {tenant, 0, 0})
  end
end
```

```elixir
# count collections
stats = :ets.new(:gc_stats, [:public])
:ok = GCStats.attach(stats)

{:ok, server} = Tenants.start_link()
:ok = Tenants.add(server, "initech", tenant_script)

for _ <- 1..2_000, do: Tenants.event(server, "initech", %{user: "ada", total: 30})

[{"initech", collections, freed}] = :ets.lookup(stats, "initech")
```

There are no events for evaluation. To time calls and count failures, wrap your
own call in `:telemetry.span/3`.

## Passing data

### Into a script

Arguments to `Lua.call_function/3` are encoded for you. A struct needs a
`Lua.Encoder` implementation. Derive one and name the fields a script may see.
A new field then stays hidden until you add it:

```elixir
# event struct
defmodule Event do
  @derive {Lua.Encoder, only: [:user, :total]}
  defstruct [:user, :total, :card_token]
end

{_, lua} = Lua.eval!(Lua.new(), "function peek(e) return e.user, e.card_token end")

{:ok, seen, _lua} =
  Lua.call_function(lua, [:peek], [struct(Event, user: "ada", total: 30, card_token: "secret")])

seen
#=> ["ada", nil]
```

### Functions a script may call

A `deflua` function is something a script can do with your application's
authority. It always works, whatever the sandbox says. Check its arguments.
Tables arrive as references: decode them with `Lua.decode!/2`, and
`Lua.Table.deep_cast/1` turns the result into maps and lists.

```elixir
# host functions
defmodule HostApi do
  use Lua.API, scope: "host"

  deflua notify(note), state do
    if !is_table(note), do: runtime_exception!("host.notify takes a table")

    note = state |> Lua.decode!(note) |> Lua.Table.deep_cast()
    {:ok, outbox} = Lua.get_private(state, :outbox)

    {[], Lua.put_private(state, :outbox, [note | outbox])}
  end
end
```

The function writes to private storage, which a script cannot read. Give each
new state the functions and an empty outbox:

```elixir
# notify
new = fn ->
  Tenant.new()
  |> Lua.put_private(:outbox, [])
  |> Lua.load_api(HostApi)
end

{:ok, server} = Tenants.start_link(new: new)
:ok = Tenants.add(server, "acme", tenant_script)

{:ok, [reply]} = Tenants.event(server, "acme", %{user: "ada", total: 500})

outbox_state = :sys.get_state(server).states["acme"]
{:ok, outbox} = Lua.get_private(outbox_state, :outbox)

{reply, outbox}
#=> {%{"count" => 1, "user" => "ada"}, [%{"total" => 500, "user" => "ada"}]}
```

`:sys.get_state/1` is here to look inside the example. A real server would send
the outbox from its callback and empty it.

What a script reads from an exception matters too. An exception raised in a
`deflua` function reaches the script's `pcall` as `"error in host function"`.
Its message reaches your application unchanged, so it may hold private data: do
not show it to the tenant. A message given to `runtime_exception!/1` reaches the
script.

### Getting data back

`Lua.decode!/2` turns a table into a list of pairs, and `deep_cast/1` turns that
into a list when the keys are `1..n`, and a map otherwise. An empty table is an
empty map. The script chooses the shape, so match on what you expect before you
use it. `:max_decode_nodes` bounds how much one decode can build.

To read a result into a struct, pass the reference `Lua.call_function/3`
returned to `Lua.decode!/3` with `into:`. A script can set only the fields the
struct's `Lua.Encoder` derive exposes. Other keys are dropped. A field that is
missing, or `nil` in Lua, keeps the struct's default. Here a script tries to
set `approved`:

```elixir
# report struct
defmodule Report do
  @derive {Lua.Encoder, only: [:user, :count]}
  @enforce_keys [:user]
  defstruct [:user, count: 0, approved: false]
end

read = fn script ->
  {[reply], lua} = Lua.eval!(Lua.new(max_decode_nodes: 100), script, decode: false)

  try do
    {:ok, Lua.decode!(lua, reply, into: Report)}
  rescue
    error in Lua.RuntimeException -> {:error, Exception.message(error)}
  end
end

[
  read.("return {user = 'ada', count = nil, approved = true}"),
  # No user, which @enforce_keys requires.
  read.("return {count = 3}"),
  # A sequence, not a table with named fields.
  read.("return {'ada', 3}"),
  # Too big, though the struct would drop the extra key.
  read.("local t = {} for i = 1, 200 do t[i] = i end return {user = 'ada', extra = t}")
]
#=> [
#   ok: %Report{user: "ada", count: 0, approved: false},
#   error: "Lua runtime error: cannot decode into Report: the following keys must also be given when building struct Report: [:user]",
#   error: "Lua runtime error: cannot decode into Report: expected a table with named fields, got a sequence",
#   error: "Lua runtime error: decoded value exceeds :max_decode_nodes (100)"
# ]
```

A result that does not fit raises `Lua.RuntimeException`, so rescue it as a
failure of the script. So does a result past `:max_decode_nodes`: the whole
table is decoded, under that limit, before the struct is built. An
`ArgumentError` means the target is wrong, such as a struct with no derive, and
is yours to fix. The values of the fields are not type-checked: `count` can
arrive as a string. Define `from_lua/1` on the struct to check them.
`Lua.Decoder` has the other targets and rules.

## When you still need a process

The limits above are checked by the VM, inside your process. They do not bound:

* the memory of a state, or of one call
* the time spent compiling, collecting, or inside one library call or one
  function of yours. A compile that has started is not interrupted
* work a host function drops (see below)

For those, run the code in a process that you can kill. Loading a script runs
its top level, so it needs the same treatment as an event.

A `%Lua{}` is [meant to stay in one
process](`m:Lua#module-keep-a-state-in-one-process`), so where you can, build the
state inside the process you may kill and send it only scripts and plain data.
The runner below is for a state which must outlive a kill. It keeps the state in
the server and copies it to a task each time, and pays for that:

```elixir
# isolated
defmodule Isolated do
  @heap_bytes 100 * 1024 * 1024
  # What may be sent back to the caller, as the size of the copy.
  @max_result_bytes 10 * 1024 * 1024
  @timeout_ms 2_000

  def run(supervisor, lua, fun) do
    metadata = Logger.metadata()

    task =
      Task.Supervisor.async_nolink(supervisor, fn ->
        Logger.metadata(metadata)

        Process.flag(:max_heap_size, %{
          size: div(@heap_bytes, :erlang.system_info(:wordsize)),
          kill: true,
          error_logger: true,
          include_shared_binaries: true
        })

        measured(fun.(lua))
      end)

    case Task.yield(task, @timeout_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, :too_large} -> {{:error, :state_too_large, "state too large"}, lua}
      {:ok, {reply, new_lua}} -> {reply, new_lua}
      {:exit, :killed} -> {{:error, :memory_limit, "killed"}, lua}
      {:exit, _reason} -> {{:error, :crashed, "crashed"}, lua}
      nil -> {{:error, :timeout, "timed out"}, lua}
    end
  end

  # A copy does not share what the original shares, so measure before sending.
  defp measured(result) do
    bytes = :erts_debug.flat_size(result) * :erlang.system_info(:wordsize)
    if bytes > @max_result_bytes, do: :too_large, else: result
  end
end
```

`include_shared_binaries` counts large strings against the limit. It needs
OTP 27 or later.

Three limits could stop a script that floods memory, and the heap limit is the
one meant to: the scripts below pass 100 MB in milliseconds. The deadline of
`Tenant` and the `@timeout_ms` of the task are backstops. Keep the timeout above
the deadline, so that a script that is only slow is stopped by the deadline,
inside the task, and keeps what it wrote. The timeout is for the work the
deadline cannot interrupt.

```elixir
# run isolated
{:ok, supervisor} = Task.Supervisor.start_link()
# A budget that can build more than the 100 MB heap holds, to show the kill.
{:ok, server} =
  Tenants.start_link(
    runner: &Isolated.run(supervisor, &1, &2),
    new: fn -> Tenant.new(max_instructions: 10_000_000) end
  )

:ok =
  Tenants.add(server, "globex", """
  count = 0

  function handle(event)
    count = count + 1
    if event.flood then
      local s = string.rep('x', 1000000)
      local kept = {}
      for i = 1, 10000 do kept[i] = s .. i end
    end
    return count
  end
  """)

# A script that floods as it loads is stopped too.
{:error, :memory_limit, _} =
  Tenants.add(server, "hooli", "local s = string.rep('x', 1000000) kept = {} for i = 1, 10000 do kept[i] = s .. i end")

{:ok, [1]} = Tenants.event(server, "globex", %{flood: false})
{:error, :memory_limit, _} = Tenants.event(server, "globex", %{flood: true})

# One large function kept in 1,000 places is small here and huge in a copy.
body = String.duplicate("x = x + 1\n", 1_000)

{:error, :state_too_large, _} =
  Tenants.add(server, "umbrella", """
  local function f() local x = 0
  #{body} return x end
  kept = {}
  for i = 1, 1000 do kept[i] = f end
  """)

Tenants.event(server, "globex", %{flood: false})
#=> {:ok, [2]}
```

What survives a kill, or a state refused as too large, is the state as it was
before that call. A tenant whose script failed this way while loading is not
added. For an event, everything the killed call did to its copy is gone: globals, private storage, the outbox.
`count` was raised during the flood, and the next event still says `2`. Effects
outside the state, such as a message your function already sent, are not undone.
A collection that was running emits `:start` and no `:stop`.

The price is that the whole state is copied to the task and back on every
event. The cost grows with the state. Copying also loses sharing: a state that
holds one large function in many places can become far larger in the other
process. No limit of `Lua.new/1` counts this, and the heap limit of the task
does not cover the copy the server gets back. So `Isolated` measures what it is
about to send with `:erts_debug.flat_size` and refuses more than
`@max_result_bytes`, here 10 MB. Large strings are not in that figure, since
both processes share them. The check takes time that grows with the figure it
finds, inside the task's timeout. Measure your own states, set the figure above
the largest one you expect, and leave room in the heap limit for the state, the
call and a collection. Keep the timeout of `GenServer.call/3` above the task's.

A heap limit is not a promise about the memory of the node. The BEAM checks it
when it collects, so one large library call can pass it first, and every process
has a limit of its own, so many jobs together use many times as much. If a
tenant must not be able to take your application down, run the scripts on a
separate BEAM node, under a container or systemd limit on memory and CPU.

### One process for each tenant

The `Tenants` server has one mailbox for everyone, and a runner like `Isolated`
copies the state on every event. The other shape is one process for each tenant,
which builds its state, keeps it, and is killed with it when something goes
wrong. A state never crosses to another process.

One deadline covers the whole request: the wait for the worker, loading the
script, the call, and reading the reply. The caller sets it, and the worker gets
what is left of it:

```elixir
# tenant worker
defmodule TenantWorker do
  # A worker which was killed is not restarted. The next request starts one.
  use GenServer, restart: :temporary

  @heap_bytes 100 * 1024 * 1024
  # How long past its deadline a request may run before the worker is killed.
  @grace_ms 500
  @max_waiting 100
  @idle_ms 60_000

  # `new` makes the state: add your functions to it there.
  def event(tenant, source, event, options \\ []) do
    options = Keyword.validate!(options, timeout: 2_000, new: &Tenant.new/0)
    deadline = now() + options[:timeout]
    request({tenant, source, options[:new]}, event, deadline)
  end

  defp request(args, event, deadline) do
    pid = worker(args, deadline)

    cond do
      is_nil(pid) ->
        {:error, :out_of_time}

      # Refuse at once rather than join a long line. The count is approximate.
      waiting(pid) >= @max_waiting ->
        {:error, :busy}

      true ->
        # Long enough for the worker to be killed first, if it has to be.
        GenServer.call(pid, {:event, event, deadline}, left(deadline) + 2 * @grace_ms)
    end
  catch
    :exit, {:timeout, _} -> {:error, :out_of_time}
    :exit, {:killed, _} -> {:error, :worker_killed}
    # The worker stopped before it read the request, so asking again is safe.
    :exit, {reason, _} when reason in [:noproc, :normal] ->
      if left(deadline) > 0, do: request(args, event, deadline), else: {:error, :out_of_time}
  end

  defp waiting(pid) do
    case Process.info(pid, :message_queue_len) do
      {_, waiting} -> waiting
      nil -> 0
    end
  end

  defp worker({tenant, _source, _new} = args, deadline) do
    case Registry.lookup(TenantRegistry, tenant) do
      [{pid, _}] -> pid
      [] -> start(args, deadline)
    end
  end

  # Starting a child has no timeout of its own, so a task asks for it.
  defp start(args, deadline) do
    task = Task.async(DynamicSupervisor, :start_child, [TenantSupervisor, {__MODULE__, args}])

    case Task.yield(task, left(deadline)) || Task.shutdown(task) do
      {:ok, {:ok, pid}} -> pid
      {:ok, {:error, {:already_started, pid}}} -> pid
      nil -> nil
    end
  end

  def start_link({tenant, _source, _new} = args) do
    heap = %{
      size: div(@heap_bytes, :erlang.system_info(:wordsize)),
      kill: true,
      error_logger: true,
      include_shared_binaries: true
    }

    name = {:via, Registry, {TenantRegistry, tenant}}
    GenServer.start_link(__MODULE__, args, name: name, spawn_opt: [max_heap_size: heap])
  end

  # Nothing slow here: the script is loaded by the first request, under its
  # deadline.
  @impl GenServer
  def init({tenant, source, new}) do
    Logger.metadata(tenant: tenant)
    {:ok, {:not_loaded, source, new}, @idle_ms}
  end

  @impl GenServer
  def handle_call({:event, event, deadline}, _from, state) do
    if left(deadline) == 0 do
      # It waited too long. The caller has its answer or is about to.
      {:reply, {:error, :out_of_time}, state, @idle_ms}
    else
      # Kills this process if the work below does not come back, whatever it
      # is doing, and even if the caller is gone.
      {:ok, timer} = :timer.kill_after(left(deadline) + @grace_ms)
      result = run(state, event, deadline)
      {:ok, :cancel} = :timer.cancel(timer)

      case result do
        {:ok, reply, lua} -> {:reply, reply, lua, @idle_ms}
        {:error, message} ->
          why = if left(deadline) == 0, do: :out_of_time, else: :bad_script
          # A copy, since a slice would keep the whole message alive.
          message = :binary.copy(binary_slice(message, 0, 1_000))
          {:stop, :normal, {:error, why, message}, state}
      end
    end
  end

  @impl GenServer
  def handle_info(:timeout, state), do: {:stop, :normal, state}

  defp run({:not_loaded, source, new}, event, deadline) do
    case Tenant.load(new.(), source, left(deadline)) do
      {:ok, lua} -> run(lua, event, deadline)
      {:error, :source_too_large} -> {:error, "source too large"}
      {:error, error} -> {:error, Exception.message(error)}
    end
  end

  defp run(lua, event, deadline) do
    {reply, lua} = Tenant.call(lua, event, left(deadline))
    {:ok, reply, lua}
  end

  defp now, do: System.monotonic_time(:millisecond)
  defp left(deadline), do: max(deadline - now(), 0)
end
```

Start the registry and the supervisor once, in your application's supervision
tree. Then call `TenantWorker.event/4` from any process. Here a script calls a
function of yours which never returns, as a stuck database query might:

```elixir
# run tenant workers
{:ok, _} = Registry.start_link(keys: :unique, name: TenantRegistry)
{:ok, _} = DynamicSupervisor.start_link(name: TenantSupervisor)

new = fn -> Lua.set!(Tenant.new(), [:wait], fn _ -> Process.sleep(:infinity) end) end

script = """
count = 0

function handle(event)
  count = count + 1
  if event.spin then while true do end end
  if event.stuck then wait() end
  return count
end
"""

event = &TenantWorker.event("initech", script, &1, new: new, timeout: 500)

[
  event.(%{}),
  # The budget stops the loop. The worker and its state live on, `count` included.
  elem(event.(%{spin: true}), 1),
  event.(%{}),
  # Nothing in the VM can stop this one, so the worker is killed.
  event.(%{stuck: true}),
  # A new worker loads the script again.
  event.(%{})
]
#=> [{:ok, [1]}, :out_of_instructions, {:ok, [3]}, {:error, :worker_killed}, {:ok, [1]}]
```

What a caller can rely on, and what it cannot:

* **A kill takes the state with it.** `count` starts again at 1. Nothing half
  written is left behind, since the only copy was in the process which died, but
  nothing is saved either. What must survive belongs in your own storage: send it
  in with the event, or write it through a function of yours. To keep the state
  itself through a kill you have to copy it out first, as `Isolated` does.
* **A kill reaches the queue.** Every request waiting for that worker gets
  `:worker_killed` too, although it did not run.
* **An error is not a kill.** A script which fails, or spends its budget or its
  deadline, keeps what it wrote before that.
* **What your function did stays done.** A kill can land in the middle of it.
  Give your own database and HTTP calls a timeout shorter than the deadline.
* **A request which timed out may still have run.** `:out_of_time` can arrive
  after the script changed its state or called your function.
* **The queue.** `GenServer.call/3` makes each caller wait for its answer, which
  slows a caller that sends events one by one. It does not limit how many callers
  there are, so the worker refuses with `:busy` past `@max_waiting`. A request
  whose deadline passes in the queue is not run.
* **Restarts.** `restart: :temporary` matters. If the supervisor restarted the
  workers, a tenant which gets one killed again and again would reach the
  supervisor's restart limit, and it would take every other tenant down with it.
* **Memory.** The two kinds of limit work together. A limit of `Lua.new/1` ends
  a call with an error and keeps the state. `max_heap_size` kills the worker, and
  counts the state, the call and collecting it together, so set `@heap_bytes`
  well above what a tenant needs. A state which grows with each event reaches it
  in the end and starts again empty. It is a limit for each worker, so 100
  tenants can use 100 times as much.

`include_shared_binaries` needs OTP 27 or later. A worker is removed after a
minute without events. If a tenant's script changes, stop its worker with
`GenServer.stop/1`, or the old script stays.

### Host functions that run Lua

A function of yours that calls back into the script has to follow these rules,
or the limits weaken:

* Return the state that the nested call returned. A function that returns the
  state it was given instead drops the instructions the nested call ran
  ([issue 471](https://github.com/deviceio/lua/issues/471)).
* If you rescue an error from `Lua.call_function!/3` and raise your own, keep
  the rescued one: `reraise/2`, or `raise Lua.RuntimeException, error`. A new
  exception built from a message drops the instructions of the failed call, and
  so does returning after a rescue
  ([issue 494](https://github.com/deviceio/lua/issues/494)).
* Do not hand the `:value` of a rescued error back to the script with the state
  you had. A table in it can turn into an unrelated table
  ([issue 513](https://github.com/deviceio/lua/issues/513)). Use
  `Lua.call_function/3`, which returns the state the value belongs to.
* Do not keep the `%Lua{}` from inside a function to run later. It does not get
  a fresh budget ([issue 480](https://github.com/deviceio/lua/issues/480)). Use
  the state a call returned.

See [Budgets and host functions](sandboxing.md#budgets-and-host-functions).

## Checklist

* One state per tenant, and one process for each tenant if they must not wait
  for each other.
* The default sandbox or a narrower one. No `Lua.Sandbox.trusted/0`.
* `:max_source_bytes` set, or your own `byte_size/1` check on the source.
* `:max_instructions`, `:max_call_depth`, `:max_string_bytes`,
  `:max_table_elements`, `:max_decode_nodes` and `:max_nesting_depth` set.
* A reply decoded with one `Lua.decode_list!/2`, and its size checked before it
  is sent on.
* `Lua.set_deadline/2` before every call.
* `gc: :auto`, or `Lua.gc/2` on a schedule of your own.
* The state from the last call kept, after errors too.
* Every `deflua` function checks its arguments, and returns the state.
* Exception messages kept from tenants.
* A process with `:max_heap_size` and a timeout, to stop a script that runs long
  or fills memory.
* A separate node with container or systemd limits, if a tenant must not be able
  to take your application down. A heap limit alone does not promise that.
* Telemetry on collections, and your own around calls.
