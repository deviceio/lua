external_resource = "README.md"

defmodule Lua do
  @moduledoc external_resource
             |> File.read!()
             |> String.split("<!-- MDOC !-->")
             |> Enum.fetch!(1)

  import Lua.VM.Special, only: [is_special: 1]

  alias Lua.Fragment.Error
  alias Lua.Fragment.Template
  alias Lua.Sandbox
  alias Lua.Util
  alias Lua.VM.AssertionError
  alias Lua.VM.Bootstrap
  alias Lua.VM.Display
  alias Lua.VM.Executor
  alias Lua.VM.Files
  alias Lua.VM.FunctionSize
  alias Lua.VM.GC
  alias Lua.VM.InternalError
  alias Lua.VM.Limits
  alias Lua.VM.ProtectedCall
  alias Lua.VM.RuntimeError
  alias Lua.VM.State
  alias Lua.VM.Stdlib.Debug
  alias Lua.VM.Table
  alias Lua.VM.TypeError
  alias Lua.VM.Value

  @typedoc """
  A Lua number as the host sees it: an integer, a float, or one of the atoms
  standing for infinity and NaN, which the BEAM cannot hold in a float. See
  [Infinity and NaN](#module-infinity-and-nan).
  """
  @type lua_number :: number() | :inf | :neg_inf | :nan

  @external_resource external_resource
  @type t :: %__MODULE__{}

  @typedoc "What `eval!/2` and `load_chunk!/2` run."
  @type script :: String.t() | Lua.Chunk.t() | Lua.Fragment.piece() | Lua.Program.t()

  # Compiler.compile/1 currently always succeeds but the spec allows {:error, _}
  # for future-proofing. Suppress dialyzer warnings on those defensive branches.
  @dialyzer {:no_match, eval!: 2, eval!: 3, parse_chunk: 1}

  # `gc_auto?` repeats `state.gc.auto?`, so that the host entry points of a state
  # which does not collect can tell from this small struct and skip the look into
  # the VM state on every call. Whatever puts a state in a new `%Lua{}` sets it.
  # `measured` is set on the `%Lua{}` a callback is handed: what was found when
  # the callback itself was measured, for measuring what it wraps. So is
  # `floor`, `state.next_id` as the callback was called: every object the running
  # script and the library functions under it hold is older.
  defstruct [:state, debug: false, gc_auto?: false, measured: nil, floor: nil]

  @default_sandbox [
    [:io, :stdin],
    [:io, :stdout],
    [:io, :stderr],
    [:io, :read],
    [:io, :write],
    [:io, :open],
    [:io, :close],
    [:io, :lines],
    [:io, :popen],
    [:io, :tmpfile],
    [:io, :output],
    [:io, :input],
    [:io, :flush],
    [:io, :type],
    [:file],
    [:os, :execute],
    [:os, :exit],
    [:os, :getenv],
    [:os, :remove],
    [:os, :rename],
    [:os, :tmpname],
    [:package],
    [:load],
    [:loadfile],
    [:require],
    [:dofile],
    [:loadstring]
  ]

  # All of `debug` but these is sandboxed, so that a function added to the
  # library is closed to scripts unless it is listed here.
  @allowed_debug ["getinfo", "traceback"]

  @sandboxed_debug for name <- Enum.sort(Debug.function_names()),
                       name not in @allowed_debug,
                       do: [:debug, String.to_atom(name)]

  @default_sandbox @default_sandbox ++ @sandboxed_debug

  # For `Lua.Sandbox.of/1`.
  @doc false
  def default_sandbox_paths, do: @default_sandbox

  defimpl Inspect do
    def inspect(_lua, _opts) do
      "#Lua<>"
    end
  end

  @doc """
  Creates a Lua state with the standard library installed

      iex> Lua.new()

  A script can call the functions that `Lua.Sandbox.default/0` allows. The other
  ones are sandboxed: they raise when called. `:sandbox` takes another selection,
  built with `Lua.Sandbox`:

      iex> lua = Lua.new(sandbox: Lua.Sandbox.allow("os.getenv"))
      iex> {[kind], _lua} = Lua.eval!(lua, ~S[return type(os.getenv("HOME"))])
      iex> kind
      "string"

      iex> lua = Lua.new(sandbox: Lua.Sandbox.block("string.rep"))
      iex> {[false, message], _lua} = Lua.eval!(lua, "return pcall(string.rep, 'x', 3)")
      iex> message
      "Lua runtime error: string.rep(_, _) is sandboxed"

  Sandboxed by default are:

  #{Enum.map_join(@default_sandbox, ", ", fn path -> "`#{Enum.join(path, ".")}`" end)}.

  Of the `debug` library only `debug.traceback` and `debug.getinfo` are left
  callable. The others can read and replace what a host's functions captured,
  and get past a `__metatable` lock.

  Allowing `require` gives a script no access to files until the host names the
  directories, with `Lua.Sandbox.require_from/2` or `set_lua_paths/2`, and then
  only to modules in those.

  ## Options
  * `:sandbox` - a `Lua.Sandbox`, which says which standard-library functions scripts have,
    e.g. `sandbox: Lua.Sandbox.allow("os.getenv")`. The default is `Lua.Sandbox.default()`.
  * `:sandboxed` and `:exclude` - the older form of `:sandbox`, see
    [below](#new/1-the-older-form-sandboxed-and-exclude).
  * `:stdout` - a function of one argument that is given what scripts print, in place of the
    host's stdout. See [below](#new/1-taking-what-scripts-print).
  * `:debug` - (default `false`) when `true`, internal Lua VM frames are preserved in stack traces
    instead of being pruned. Useful when debugging library bugs.
  * `:max_call_depth` - (default `:infinity`) caps the depth of nested function calls. When a
    script recurses deeper than this, a catchable `"stack overflow"` runtime error is raised
    instead of letting the recursion exhaust the host process. Accepts a positive integer or
    `:infinity` for no limit. Functions called from library code (`pcall`, `table.sort`,
    `string.gsub`, metamethods, `__call`) count like direct calls.

    Note: this VM does not implement proper tail-call optimization, so a call in tail position
    (`return f(x)`) consumes a frame like any other call. A finite `:max_call_depth` therefore
    bounds tail recursion too — including loops that PUC-Lua would run indefinitely. Leave the
    default `:infinity` if you rely on unbounded tail recursion.

        iex> lua = Lua.new(max_call_depth: 10)
        iex> {[false, message], _lua} = Lua.eval!(lua, "local function f() return f() end return pcall(f)")
        iex> message =~ "stack overflow"
        true

  * `:max_string_bytes` - (default 256 MiB) ceiling for the strings the VM builds from
    other values, whether via `..`, `string.rep`, `string.format`, `string.gsub`,
    `string.pack`, `string.char`, `utf8.char`, `table.concat`, `debug.traceback`,
    `os.date`, or a `load` reader, and for the line `print` writes. An oversized result raises a catchable
    `"resulting string too large"` error — the size is computed *before* allocating, so the
    bomb is refused rather than detected after the fact. Accepts a positive integer or
    `:infinity` for no limit (matching `:max_call_depth` and `:max_instructions`).

    The ceiling is not a cap on every string a script can hold. A string a script already
    has is never re-checked, and a string that is only a message may go past it by a
    bounded amount: `error/2` with a string message prepends a `source:line: ` position
    prefix (the length of the chunk name plus a few bytes) to a message that was itself
    already within the ceiling, and `string.format` builds the one conversion piece it is
    working on (at most 99 bytes of padding, or one escaped `%q` argument) before it
    refuses. Neither grows with the number of arguments or frames.

    When running the VM inside a process capped with `:max_heap_size`, set this comfortably
    below the heap cap: the default ceiling permits strings large enough to trip a smaller
    heap cap mid-allocation, where the kill depends on garbage-collection timing rather than
    a deterministic refusal.

        iex> lua = Lua.new(max_string_bytes: 1024)
        iex> {[false, message], _lua} = Lua.eval!(lua, "return pcall(string.rep, 'x', 2048)")
        iex> message =~ "resulting string too large"
        true

  * `:max_nesting_depth` - (default `200`, PUC-Lua's own limit) refuses source with more than this many
    levels open at once, counting what PUC-Lua counts against its limit of 200: each
    statement, each subexpression (an operand in parentheses, the operand of a unary
    operator, the right operand of a binary one, a table field, a call argument, an index
    key) and each further target of a multiple assignment. Chains that lean left, such as
    `a + b + c`, `a.b.c` or `f()()`, and `elseif` branches add none. The parser stops at
    the first level too many, before it has built the rest of the tree; the source is
    still tokenized in full. It applies to `Lua.eval!/2`, `Lua.load_chunk!/2`, and to
    `load` and `require` inside a script, but not to `Lua.parse_chunk/1` or the `~LUA`
    sigil, which take no state. Accepts a positive integer or `:infinity`. Pass
    `max_nesting_depth: :infinity` to turn the limit off.

        iex> lua = Lua.new(max_nesting_depth: 3)
        iex> {:error, error} =
        ...>   try do
        ...>     Lua.eval!(lua, "return ((1))")
        ...>   rescue
        ...>     error in Lua.CompilerException -> {:error, error}
        ...>   end
        iex> Exception.message(error) =~ "too many C levels (limit is 3)"
        true

  * `:max_source_bytes` - (default `:infinity`) refuses source longer than this many bytes,
    before it is lexed or compiled. It applies to `Lua.eval!/2` and `Lua.load_chunk!/2`,
    which raise `Lua.CompilerException`; to `load` inside a script, which returns
    `nil, message`; to `require`, which raises a Lua error; and to `Lua.load_file!/2`. A file is
    not read past the limit, and a `load` reader is stopped at
    the first piece that passes it, before the pieces are joined. It does not apply to
    `Lua.parse_chunk/1` or the `~LUA` sigil, which take no state, or to a chunk that is
    already compiled. A `Lua.Fragment` or `Lua.Program`, whose text is often built from
    data, is measured on its text when it is evaluated or loaded. Accepts a positive integer or `:infinity` for no limit.

        iex> lua = Lua.new(max_source_bytes: 32, sandboxed: [])
        iex> {[result, message], _lua} = Lua.eval!(lua, "return load(('x'):rep(33))")
        iex> {result, message}
        {nil, "source exceeds max_source_bytes (32 bytes)"}

  * `:max_instructions` - (default `:infinity`) caps the number of VM instructions a single
    evaluation may execute. When a script exceeds this budget, a catchable
    `"instruction budget exceeded"` runtime error is raised, giving library consumers a
    deterministic CPU bound without wrapping each call in a host `Task` + wall-clock timeout.
    Accepts a positive integer or `:infinity` for no limit. The budget is enforced at loop
    back-edges and call boundaries, so the default `:infinity` path carries no per-instruction
    cost. The budget is fresh per top-level evaluation and recoverable via `pcall`.
    A top-level `Lua.eval!/2`, `Lua.call_function/3` or `Lua.call_function!/3` starts from a
    fresh budget, so a host that keeps one `%Lua{}` and calls it repeatedly is never charged
    for earlier calls. A call or evaluation made from inside a running evaluation (a host
    function that a script calls, which calls `Lua.call_function/3` or `Lua.eval!/2`) is part
    of that evaluation: it is charged to the running budget and call depth and cannot reset
    them.

    The instructions a nested evaluation ran stay charged only when the callback returns the
    state that evaluation produced. Returning the state the callback was handed drops them.

        iex> lua = Lua.new(max_instructions: 1000)
        iex> lua = Lua.set!(lua, [:work], fn _args, state ->
        ...>   {_, state} = Lua.eval!(state, "for i = 1, 600 do end")
        ...>   {[], state}
        ...> end)
        iex> {[false, message], _lua} = Lua.eval!(lua, "return pcall(function() work() work() end)")
        iex> message =~ "instruction budget exceeded"
        true

    A nested call that fails has no state to return, so its instructions and the changes it
    made travel on the error. They are kept when the host function lets the error through,
    or raises an exception that keeps the rescued one: `reraise/2`,
    `raise Lua.RuntimeException, e`, or any exception with the rescued one in an `:original`
    field. An exception built from nothing but a message does not keep it, and the
    instructions and changes of the failed call are dropped. So are they when the host
    function rescues the error and returns.

    What the script's `pcall` gets depends on which exception leaves the host function.
    With `reraise/2` or `raise Lua.RuntimeException, e` it is the error value as the failed
    code raised it, whatever its type, and not the message the host reads from the
    exception. A table in it is there for the script or for the host to decode. With an
    exception of your own it is the string `"error in host function"`, even when the
    rescued one is in its `:original` field. This holds for a limit error, such as
    `instruction budget exceeded`, as for any other.

    To rescue the error and hand its value on yourself, use `call_function/3`, which
    returns the state the value belongs to. A table, function or userdata in an error value
    from `call_function!/3` belongs to no state the host function holds, on its own or
    inside another value such as `{[nil, e.value], lua}`. Handing it back with that state
    is not reliably rejected: the next one made, by the script or by the host, can take the
    same id, and the script then sees that unrelated value as the error. The host function
    does not have to create anything for this to happen.

    The `%Lua{}` handed to a host function belongs to the running evaluation. To run more Lua
    later, use the state an evaluation returned. A state kept from inside a callback and
    evaluated later continues from the instruction tally and call depth it had inside the
    callback, and does not get a fresh budget.

        iex> host = self()
        iex> lua = Lua.new(max_instructions: 1000)
        iex> lua = Lua.set!(lua, [:keep], fn _args, state ->
        ...>   send(host, {:kept, state})
        ...>   []
        ...> end)
        iex> {[], lua} = Lua.eval!(lua, "for i = 1, 900 do end keep()")
        iex> kept = receive do: ({:kept, state} -> state)
        iex> {[], _lua} = Lua.eval!(lua, "for i = 1, 200 do end")
        iex> {[false, message], _lua} = Lua.eval!(kept, "return pcall(function() for i = 1, 200 do end end)")
        iex> message =~ "instruction budget exceeded"
        true

    Work inside stdlib calls is charged too, one instruction per 16 units: a byte scanned or
    built, an element visited or returned, a pattern-matcher step, a stack level listed by
    `debug.traceback`. Following a chain of `__index` or `__newindex` tables costs one unit
    a table, charged in whole instructions. Once the budget is spent, no such work gets
    through, however small.

    A table constructor stores its positional values (`{1, 2, 3, ...}`) 50 at a time, in the
    order written, the last group holding what is left. A call or `...` written last is not
    one of those: whatever it returns, however many values that is, is stored with the last
    group and adds to its size. A group of 50 or more values costs one instruction for every
    16 of them, rounded down (3 for a group of exactly 50), and checks the deadline. A
    smaller group costs nothing. Named fields (`{a = 1}`) do not count.

    Strings are charged at that rate for the bytes built, by `..` as well as by the
    library, and so is a type or argument error message over 256 bytes that `pcall` or
    `xpcall` catches. A call with a budget of `B` instructions therefore builds less than
    `16 * B` bytes of strings, plus at most 63 bytes for each `..`, 15 for each library
    call and 256 for each error it catches. A `..` result under 64 bytes costs nothing extra. `..` is
    charged for its whole result, so appending to a string in a loop costs the square of
    its length; `table.concat` does not.

        iex> lua = Lua.new(max_instructions: 1000)
        iex> {[false, message], _lua} =
        ...>   Lua.eval!(lua, "return pcall(function() local s = 'x' for i = 1, 30 do s = s .. s end end)")
        iex> message =~ "instruction budget exceeded"
        true

    Compiling inside a running script is charged as well: 4 instructions for each byte of
    source given to `load`, and of a module file when `require` or a package searcher loads
    it. The charge is made before the compile starts, so a budget that cannot afford the
    source refuses it uncompiled, and the deadline is checked then too. A module already in
    `package.loaded` costs nothing. Compiling the script you hand to `Lua.eval!/2` or
    `Lua.load_chunk!/2` is not charged; bound that with `:max_source_bytes`.

        iex> lua = Lua.new(max_instructions: 1000)
        iex> {[false, message], _lua} = Lua.eval!(lua, "return pcall(function() while true do end end)")
        iex> message =~ "instruction budget exceeded"
        true

  * `:max_table_elements` - (default 1,000,000) the most elements one stdlib call may produce
    or walk (`table.unpack`, `table.concat`, `string.byte`, …), checked before the work starts.
    Accepts a positive integer or `:infinity`.

        iex> lua = Lua.new(max_table_elements: 100)
        iex> {[false, message], _lua} = Lua.eval!(lua, "return pcall(table.unpack, {}, 1, 1000)")
        iex> message =~ "too many results to unpack"
        true

  * `:max_decode_nodes` - (default 5,000,000) caps the expanded size of a result decoded to
    Elixir, counting the value and every table entry as one node. Past it, decoding raises
    `Lua.RuntimeException`. On by default, so a result of more than 5,000,000 nodes raises
    unless the host raises the cap. Accepts a positive integer, or `:infinity` for no limit.

        iex> lua = Lua.new(max_decode_nodes: 100)
        iex> Lua.eval!(lua, "local t = {} for i = 1, 20 do t = {t, t} end return t")
        ** (Lua.RuntimeException) Lua runtime error: decoded value exceeds :max_decode_nodes (100)

  * `:max_shared_function_words` - (default 1,000,000) for host callbacks that wrap functions a
    script hands them: the most words a wrapped function may hold on account of capturing
    wrapped functions more than once. Accepts a positive integer or `:infinity`. See
    the "Functions a script combines" section of the sandboxing guide.

  * `:max_function_terms` - (default 4,000,000) the most terms a function made while Lua runs may
    capture. Accepts a positive integer or `:infinity`.

  ## Taking what scripts print

  `:stdout` is given everything `print` writes, and `io.write` and `io.stderr`
  when scripts have `io` (see `Lua.Sandbox.files/3`), as the bytes a script
  wrote. One `print` is one call, with its newline; `io.write` is one call for
  each argument.

      iex> me = self()
      iex> lua = Lua.new(stdout: &send(me, {:out, &1}))
      iex> {_, _lua} = Lua.eval!(lua, ~S[print("a", 1)])
      iex> receive do
      ...>   {:out, text} -> text
      ...> end
      "a\\t1\\n"

  The function runs in the process that runs the script, and what it returns is
  ignored. It cannot change the Lua state, so to collect the output, send it to
  a process, or write it to an `IO` device with `IO.binwrite/2`. The bytes need
  not be valid UTF-8. To keep them as they are in a `StringIO`, open it with
  `StringIO.open("", encoding: :latin1)`: one opened the default way stores
  `é` as `Ã©`. What the function raises is an error of the script, as from any
  host function.

  A call costs a script instructions for itself and for the bytes passed, so
  `:max_instructions` bounds the output. That budget is for the script's work and
  is not a size for what you keep: a host that collects output should set a limit
  of its own on it.

  ## Random numbers

  The generator behind `math.random` is part of the state, like everything
  else in a `%Lua{}`. A state that has not drawn or seeded yet takes an
  unpredictable seed on its first draw. After that, evaluating from the same
  `%Lua{}` again gives the same numbers, and the returned one carries on:

      iex> {_, lua} = Lua.eval!(Lua.new(), "math.random()")
      iex> {first, next_lua} = Lua.eval!(lua, "return math.random(1000000000)")
      iex> {again, _lua} = Lua.eval!(lua, "return math.random(1000000000)")
      iex> {second, _lua} = Lua.eval!(next_lua, "return math.random(1000000000)")
      iex> {first == again, first == second}
      {true, false}

  A host that reuses one state for many evaluations and wants fresh numbers in
  each can seed it each time. A script gets reproducible numbers by calling
  `math.randomseed` itself.

      iex> {_, lua} = Lua.eval!(Lua.new(), "math.random()")
      iex> <<seed::signed-64>> = :crypto.strong_rand_bytes(8)
      iex> {_, seeded} = Lua.call_function!(lua, [:math, :randomseed], [seed])
      iex> {_numbers, _lua} = Lua.eval!(seeded, "return math.random()")

  `:rand.seed/2` in the host has no effect on scripts.

  ## Garbage collection

  A state keeps every table, closure cell and userdata a script creates until
  it is collected. Nothing is collected unless you ask for it, either by
  calling `gc/2` yourself or with these options.

  * `:gc` - (default `:manual`) `:auto` collects whenever `eval!/3`,
    `call_function/3` or `call_function!/3` hands the state back and no other
    Lua is running on it, and also while a script runs. During a run a loop
    frees only what was made after it was entered, so everything your Elixir
    code already holds is left alone. Not all garbage can be found that way:
    what many short calls of `pcall` or a metamethod leave behind waits for
    the loop around them to collect it, and what `table.unpack` reads through
    `__index`, or a deep recursion through `pcall` makes, waits until the
    library function returns.
    The full collections among them also clear the weak entries of tables
    with a `__mode` (see `gc/2`).
  * `:gc_minor_after` - (default 1,000) how many new tables, cells and userdata
    make the next collection worth running. Higher collects less often and
    holds more garbage in between.
  * `:gc_major_pause` - (default 200) a percentage, with Lua's meaning of
    "pause": the whole heap is collected again once it reaches this share of
    what survived the last full collection. At least 100.

  The two thresholds also pace `gc/2` in its default `:auto` mode.

  Whether a state collects by itself is recorded on the `%Lua{}` struct too, so
  if you put a state into a `%Lua{}` yourself, keep the rest of the struct it
  came from (`%{lua | state: state}`); a new struct does not collect.

      iex> lua = Lua.new(gc: :auto, gc_minor_after: 1)
      iex> {_, lua} = Lua.eval!(lua, "for i = 1, 100 do local t = {i} end")
      iex> map_size(lua.state.tables) < 100
      true

  **Which references stay valid.** A reference to a table, function or
  userdata that you hold when a call begins is valid until that call returns.
  After that it stays valid only if Lua can still reach it, or it is in
  private storage. A call here is anything that runs Lua, such as `eval!/3` or
  `call_function/3`. Write your code to this rule even where a reference
  happens to live longer; "What you can rely on" in `gc/2` has the whole of
  it, including the one thing a callback must know about calling `gc/2`
  itself. A reference held only by your Elixir code may be freed:

      iex> lua = Lua.new(gc: :auto, gc_minor_after: 1, gc_major_pause: 100)
      iex> {[table], lua} = Lua.eval!(lua, "return {1, 2}", decode: false)
      iex> Lua.decode!(lua, table)
      [{1, 1}, {2, 2}]
      iex> {_, lua} = Lua.eval!(lua, "kept = {} for i = 1, 10 do kept[i] = {} end")
      iex> try do
      ...>   Lua.decode!(lua, table)
      ...> rescue
      ...>   error in Lua.RuntimeException -> Exception.message(error) =~ "not in this Lua state"
      ...> end
      true

  To keep a reference for later, store it where Lua can reach it
  (`set!/3` a global, or `put_private/3`). The `:keep` option of `gc/2` covers
  only the collection it is passed to, so it does not protect a reference from
  the next automatic one.

  ## The older form: `:sandboxed` and `:exclude`

  These two options came before `Lua.Sandbox`. They still work in every 1.x
  release and behave as they always did, but new code should use `:sandbox`. They
  cannot be combined with it.

  Both take lists of paths, such as `[:os, :exit]`. `:sandboxed` replaces the whole
  default list, so everything not in it is allowed, `load`, `require` and
  `os.getenv` included. `:exclude` removes entries from the list, path for path, so
  `exclude: [[:debug]]` allows nothing: name each function.

      iex> lua = Lua.new(exclude: [[:os, :getenv]])
      iex> Lua.Sandbox.of(lua) == Lua.Sandbox.allow("os.getenv")
      true

  | Older form | With `Lua.Sandbox` |
  | --- | --- |
  | `exclude: [[:os, :getenv]]` | `sandbox: Sandbox.allow("os.getenv")` |
  | `exclude: [[:require], [:package]]`, then `set_lua_paths/2` | `sandbox: Sandbox.require_from("priv/lua")` |
  | `sandboxed: []` | `sandbox: Sandbox.trusted()` |
  | `sandboxed: [[:os, :exit]]` | `sandbox: Sandbox.block(Sandbox.trusted(), "os.exit")` |
  | the default list and `[:string, :rep]` | `sandbox: Sandbox.block("string.rep")` |

  ## Skipping the reload check

  The standard library is built once and shared by later calls. In interactive
  mode (`iex`, `mix run`, `mix test`) each call first checks that the modules it
  was built from have not been reloaded; a release does not check. To skip the
  check outside development in interactive mode too, set this when the library
  is compiled:

      # config/prod.exs
      config :lua, check_reloads: false

  It defaults to `true`. With it off, code that is reloaded at runtime leaves
  the shared library stale, which raises `badfun` errors once the old code is
  purged.
  """
  @spec new(keyword()) :: t()
  def new(opts \\ [])

  # A VM made with no options is the same value every time, so it is built once
  # and the options are not read again.
  def new([]), do: Bootstrap.fetch({__MODULE__, :new_lua}, fn -> build([]) end)

  # With one sandbox option every limit is at its default, so there is nothing
  # to validate. The templates carry them all but the nesting limit.
  def new(sandboxed: sandboxed), do: sandboxed |> template([]) |> limit_nesting()
  def new(exclude: exclude), do: @default_sandbox |> template(exclude) |> limit_nesting()

  def new(opts), do: build(opts)

  defp limit_nesting(%{state: %{cold: cold} = state} = lua) do
    %{lua | state: %{state | cold: %{cold | max_nesting_depth: default_max_nesting_depth()}}}
  end

  defp default_max_nesting_depth, do: 200

  defp build(opts) do
    given = opts

    opts =
      Keyword.validate!(opts, [
        :sandbox,
        stdout: nil,
        sandboxed: @default_sandbox,
        exclude: [],
        debug: false,
        max_call_depth: :infinity,
        max_string_bytes: Limits.max_string_bytes(),
        max_nesting_depth: default_max_nesting_depth(),
        max_source_bytes: :infinity,
        max_instructions: :infinity,
        max_table_elements: Limits.max_element_count(),
        max_decode_nodes: Limits.max_decode_nodes(),
        max_shared_function_words: Limits.max_shared_function_words(),
        max_function_terms: Limits.max_function_terms(),
        gc: :manual,
        gc_minor_after: 1_000,
        gc_major_pause: 200
      ])

    sandboxed = Keyword.fetch!(opts, :sandboxed)
    exclude = Keyword.fetch!(opts, :exclude)
    debug = Keyword.fetch!(opts, :debug)
    max_call_depth = validate_max_call_depth!(Keyword.fetch!(opts, :max_call_depth))
    max_string_bytes = validate_max_string_bytes!(Keyword.fetch!(opts, :max_string_bytes))
    max_nesting_depth = validate_limit!(:max_nesting_depth, Keyword.fetch!(opts, :max_nesting_depth))
    max_source_bytes = validate_limit!(:max_source_bytes, Keyword.fetch!(opts, :max_source_bytes))
    max_instructions = validate_max_instructions!(Keyword.fetch!(opts, :max_instructions))
    max_table_elements = validate_max_table_elements!(Keyword.fetch!(opts, :max_table_elements))
    max_decode_nodes = validate_max_decode_nodes!(Keyword.fetch!(opts, :max_decode_nodes))

    max_shared_function_words =
      validate_limit!(:max_shared_function_words, Keyword.fetch!(opts, :max_shared_function_words))

    max_function_terms = validate_limit!(:max_function_terms, Keyword.fetch!(opts, :max_function_terms))
    gc_auto? = validate_gc!(Keyword.fetch!(opts, :gc))
    gc_minor_after = validate_gc_minor_after!(Keyword.fetch!(opts, :gc_minor_after))
    gc_major_pause = validate_gc_major_pause!(Keyword.fetch!(opts, :gc_major_pause))
    stdout = validate_stdout!(Keyword.fetch!(opts, :stdout))

    lua =
      case Keyword.fetch(opts, :sandbox) do
        :error -> template(sandboxed, exclude)
        {:ok, sandbox} -> sandbox_template(sandbox, given)
      end

    state = %{
      lua.state
      | max_call_depth: max_call_depth,
        max_string_bytes: max_string_bytes,
        max_instructions: max_instructions,
        cold:
          with_limits(
            lua.state.cold,
            max_nesting_depth,
            max_source_bytes,
            max_table_elements,
            max_decode_nodes,
            max_shared_function_words,
            max_function_terms
          ),
        gc_at: if(gc_auto?, do: 0, else: lua.state.gc_at),
        gc: %{
          lua.state.gc
          | auto?: gc_auto?,
            minor_after: gc_minor_after,
            major_pause: gc_major_pause
        }
    }

    state = if stdout, do: %{state | cold: %{state.cold | stdout: stdout}}, else: state

    %{lua | debug: debug, gc_auto?: gc_auto?, state: if(gc_auto?, do: GC.start_pacing(state), else: state)}
  end

  # The template's own map when the limits are its own, so that nothing is copied.
  defp with_limits(
         %{
           max_nesting_depth: max_nesting_depth,
           max_source_bytes: max_source_bytes,
           max_table_elements: max_table_elements,
           max_decode_nodes: max_decode_nodes,
           max_shared_function_words: max_shared_function_words,
           max_function_terms: max_function_terms
         } = cold,
         max_nesting_depth,
         max_source_bytes,
         max_table_elements,
         max_decode_nodes,
         max_shared_function_words,
         max_function_terms
       ), do: cold

  defp with_limits(
         cold,
         max_nesting_depth,
         max_source_bytes,
         max_table_elements,
         max_decode_nodes,
         max_shared_function_words,
         max_function_terms
       ),
       do: %{
         cold
         | max_nesting_depth: max_nesting_depth,
           max_source_bytes: max_source_bytes,
           max_table_elements: max_table_elements,
           max_decode_nodes: max_decode_nodes,
           max_shared_function_words: max_shared_function_words,
           max_function_terms: max_function_terms
       }

  # A freshly built VM is a pure function of the sandbox options — the limits
  # and `:debug` are patched onto the finished struct above, and every later
  # mutation is copy-on-write — so three shapes are memoized rather than
  # rebuilt: the finished VM of `Lua.new/0`, the fully sandboxed template and
  # the install before any sandboxing. Installing the standard library was four
  # fifths of what `new/1` cost, and it produces the same value every time.
  #
  # The default sandbox options hit the fully sandboxed template, and `:exclude`
  # starts from it. Anything else pays only for its own sandbox pass, over the
  # install before sandboxing.
  defp template(@default_sandbox, []) do
    Bootstrap.fetch({__MODULE__, :default_lua}, fn -> unnamed(sandbox_all(@default_sandbox, [])) end)
  end

  # The default list with some paths left out, which is what `:exclude` asks for.
  # The default template already has every stub, so put back the library's own
  # value at each excluded path and do not build the others again. A path the
  # library has nothing at, such as `io.popen`, has no value to put back.
  defp template(@default_sandbox, exclude) do
    base = base_state()

    restored =
      for path <- @default_sandbox, path in exclude do
        keys = Enum.map(path, &to_lua_key/1)
        {path, keys, find_global(base, keys)}
      end

    if Enum.any?(restored, fn {_path, _keys, value} -> is_nil(value) end) do
      unnamed(sandbox_all(@default_sandbox, exclude))
    else
      lua = template(@default_sandbox, [])
      {_, blocked} = lua.state.cold.sandbox

      {lua, blocked} =
        Enum.reduce(restored, {lua, blocked}, fn {path, keys, value}, {lua, blocked} ->
          {put_global(lua, keys, value), List.delete(blocked, path)}
        end)

      unnamed(%{lua | state: %{lua.state | cold: %{lua.state.cold | sandbox: {:trusted, blocked}}}})
    end
  end

  defp template(sandboxed, exclude), do: sandbox_all(sandboxed, exclude)

  # The paths closed by default are recorded as any other, and counted, so that
  # `Lua.Sandbox.of/1` can tell them from the paths a host names. A list given as
  # `:sandboxed` is named by the host.
  defp unnamed(%{state: %{cold: cold} = state} = lua) do
    {_, paths} = cold.sandbox
    %{lua | state: %{state | cold: %{cold | sandbox: {{:defaults, length(paths)}, paths}}}}
  end

  defp sandbox_all(sandboxed, exclude) do
    lua = %__MODULE__{state: base_state()}

    sandboxed
    |> Enum.reject(fn path -> path in exclude end)
    |> Enum.reduce(lua, &sandbox(&2, &1))
  end

  defp sandbox_template(%Sandbox{} = sandbox, given) do
    # They say the same thing in another way, so there is no telling which was meant.
    if Keyword.has_key?(given, :sandboxed) or Keyword.has_key?(given, :exclude) do
      raise ArgumentError,
            ":sandbox cannot be combined with :sandboxed or :exclude. " <>
              "Say it all in :sandbox: Lua.Sandbox.allow/2 does what :exclude did"
    end

    default = Sandbox.default()

    lua =
      cond do
        sandbox.functions == default.functions -> template(@default_sandbox, [])
        sandbox.functions == Sandbox.trusted().functions -> %__MODULE__{state: base_state()}
        true -> apply_changes(template(@default_sandbox, []), own_changes(default, sandbox))
      end

    # The file system is kept apart, in `state.cold.files`: it changes as scripts run.
    state = %{lua.state | cold: %{lua.state.cold | sandbox: {%{sandbox | files: nil}, []}}}
    lua = %{lua | state: Lua.VM.Stdlib.Io.attach(state, sandbox)}

    case sandbox.require_paths do
      [] -> lua
      paths -> set_lua_paths(lua, paths)
    end
  end

  defp sandbox_template(other, _given) do
    raise ArgumentError, ":sandbox must be a Lua.Sandbox, such as Lua.Sandbox.default(), got: #{inspect(other)}"
  end

  # What `apply_changes/2` has to do. The functions over a file system are not
  # copied from the base state: `Lua.VM.Stdlib.Io.attach/2` puts them in.
  defp own_changes(default, %Sandbox{files: files} = sandbox) do
    Enum.reject(Sandbox.changes(default, sandbox), &attached?(&1, files))
  end

  # `lfs` is in no state without a file system, so there is nothing to block.
  defp attached?({["lfs" | _], status}, files), do: files == nil or status != :block
  defp attached?({_path, _status}, nil), do: false
  defp attached?({path, status}, _files), do: status == :allow and Enum.join(path, ".") in Sandbox.file_functions()

  # Starts from the default template, so a sandbox costs what it changes.
  defp apply_changes(lua, changes) do
    base = base_state()

    Enum.reduce(changes, lua, fn
      {path, :allow}, lua -> put_global(lua, path, get_global(base, path))
      {path, :block}, lua -> sandbox(lua, path)
      {path, :remove}, lua -> put_global(lua, path, nil)
    end)
  end

  # Raw reads and writes of a value already in Lua's form. The standard
  # library's tables are the same references in every template.
  defp get_global(state, [name]), do: State.get_global(state, name)

  defp get_global(state, [library, name]) do
    {:tref, _id} = table = State.get_global(state, library)
    Map.get(State.get_table(state, table).data, name)
  end

  defp find_global(state, [name]), do: State.get_global(state, name)

  defp find_global(state, [library, name]) do
    case State.get_global(state, library) do
      {:tref, _id} = table -> Map.get(State.get_table(state, table).data, name)
      nil -> nil
    end
  end

  defp put_global(lua, [name], value), do: %{lua | state: State.set_global(lua.state, name, value)}

  defp put_global(lua, [library, name], value) do
    {:tref, _id} = table = State.get_global(lua.state, library)
    state = State.update_table(lua.state, table, &Table.put(&1, name, value))
    %{lua | state: state}
  end

  # The paths `new/1` closes when it is given no `:sandboxed`, as `Lua.docs/1`
  # names them. Made once.
  @default_sandbox_names Enum.map(@default_sandbox, fn path -> Enum.map(path, &Atom.to_string/1) end)

  @doc false
  def default_sandbox_names, do: @default_sandbox_names

  @doc false
  # The standard library with nothing closed, as `Lua.new/1` starts from it.
  def base_state do
    Bootstrap.fetch({__MODULE__, :base_state}, fn -> Lua.VM.Stdlib.install(State.new()) end)
  end

  defp validate_max_call_depth!(:infinity), do: :infinity
  defp validate_max_call_depth!(depth) when is_integer(depth) and depth > 0, do: depth

  defp validate_max_call_depth!(other) do
    raise ArgumentError,
          ":max_call_depth must be a positive integer or :infinity, got: #{inspect(other)}"
  end

  defp validate_max_string_bytes!(:infinity), do: :infinity
  defp validate_max_string_bytes!(bytes) when is_integer(bytes) and bytes > 0, do: bytes

  defp validate_max_string_bytes!(other) do
    raise ArgumentError,
          ":max_string_bytes must be a positive integer or :infinity, got: #{inspect(other)}"
  end

  defp validate_max_instructions!(:infinity), do: :infinity

  defp validate_max_instructions!(instruction_count) when is_integer(instruction_count) and instruction_count > 0,
    do: instruction_count

  defp validate_max_instructions!(other) do
    raise ArgumentError,
          ":max_instructions must be a positive integer or :infinity, got: #{inspect(other)}"
  end

  defp validate_max_table_elements!(:infinity), do: :infinity
  defp validate_max_table_elements!(count) when is_integer(count) and count > 0, do: count

  defp validate_max_table_elements!(other) do
    raise ArgumentError,
          ":max_table_elements must be a positive integer or :infinity, got: #{inspect(other)}"
  end

  defp validate_limit!(_option, :infinity), do: :infinity
  defp validate_limit!(_option, limit) when is_integer(limit) and limit > 0, do: limit

  defp validate_limit!(option, other) do
    raise ArgumentError, "#{inspect(option)} must be a positive integer or :infinity, got: #{inspect(other)}"
  end

  defp validate_max_decode_nodes!(:infinity), do: :infinity
  defp validate_max_decode_nodes!(nodes) when is_integer(nodes) and nodes > 0, do: nodes

  defp validate_max_decode_nodes!(other) do
    raise ArgumentError,
          ":max_decode_nodes must be a positive integer or :infinity, got: #{inspect(other)}"
  end

  defp validate_stdout!(fun) when is_nil(fun) or is_function(fun, 1), do: fun

  defp validate_stdout!(other),
    do: raise(ArgumentError, ":stdout must be a function of one argument, got: #{inspect(other)}")

  defp validate_gc!(:manual), do: false
  defp validate_gc!(:auto), do: true
  defp validate_gc!(other), do: raise(ArgumentError, ":gc must be :manual or :auto, got: #{inspect(other)}")

  defp validate_gc_minor_after!(count) when is_integer(count) and count > 0, do: count

  defp validate_gc_minor_after!(other),
    do: raise(ArgumentError, ":gc_minor_after must be a positive integer, got: #{inspect(other)}")

  defp validate_gc_major_pause!(percent) when is_integer(percent) and percent >= 100, do: percent

  defp validate_gc_major_pause!(other),
    do: raise(ArgumentError, ":gc_major_pause must be an integer of at least 100, got: #{inspect(other)}")

  @doc """
  Lua written in Elixir source, parsed while the module compiles.

  Without holes it is a compiled `t:Lua.Chunk.t/0`:

      iex> {values, _lua} = Lua.eval!(~LUA"return 2 + 2")
      iex> values
      [4]

  `\#{}` is a hole. It holds an Elixir expression whose result is put into the
  program as a value, a name or a piece of Lua, never as source text, and the
  sigil is then a `t:Lua.Fragment.t/0`:

      iex> name = "Ada"
      iex> {values, _lua} = Lua.eval!(~LUA[return "hi " .. \#{name}])
      iex> values
      ["hi Ada"]

  Text that is one expression rather than statements, such as
  `~LUA[{retries = 3}]`, is a fragment too. See `Lua.Fragment` for the builders
  and the guide "Composing Lua programs" for every position a hole can be in.

  A hole cannot sit inside a Lua string, comment or name. For the text `\#{`
  itself write `\\\#{`, and write the length of a table constructor as `# {...}`.

  If the code cannot be lexed and parsed, a `Lua.CompilerException` is raised
  while the module compiles:

      #iex> ~LUA":not_lua"
      ** (Lua.CompilerException) Failed to compile Lua!

  The `c` modifier asks for a whole program. The template takes no holes, and it
  is a compile error unless it is a `Lua.Chunk` on its own, so a `break` outside
  a loop or a `goto` without its label is found when the module is compiled.
  Without `c`, such a template is a fragment for a larger program.

  The `p` modifier asks for a prepared template, one compiled with the module so
  that running it only writes the values in. It is a compile error where a hole
  stands for a statement, a name, a key or something called, since that is
  compiled each time it runs. What a hole is given can still take that path;
  `Lua.Fragment.prepared?/1` tells.
  """
  defmacro sigil_LUA({:<<>>, meta, [text]}, modifiers) when is_binary(text) and modifiers in [[], ~c"c", ~c"p"] do
    # A heredoc's text starts on the line after the sigil.
    first_line = if meta[:indentation], do: __CALLER__.line + 1, else: __CALLER__.line
    file = Path.relative_to_cwd(__CALLER__.file)
    site = %{text: text, file: file, first_line: first_line, column: template_column(meta)}
    {scanned, holes} = Template.scan(site)

    whole_program? = modifiers == ~c"c"
    if whole_program? and holes != [], do: Template.hole_in_program!(site, hd(holes))

    if holes == [] do
      Macro.escape(constant_template(scanned, site, whole_program?))
    else
      {kind, ast} = Template.parse!(scanned, holes, site)
      template = %{kind: kind, ast: Template.locate(ast, file, first_line), file: file}

      values =
        Enum.map(holes, fn hole ->
          position = Template.position(text, hole, first_line, site.column)

          quoted =
            Code.string_to_quoted!(hole.code, line: position.line, column: position.column + 2, columns: true, file: file)

          {quoted, Macro.escape(position)}
        end)

      # Where every hole takes a value, the template is compiled here, once.
      case Lua.Fragment.Prepared.attempt(template, length(holes)) do
        unprepared when not is_map(unprepared) ->
          if modifiers == ~c"p", do: Template.not_prepared!(site, hd(holes), unprepared)

          quote do
            Lua.Fragment.Fill.fill(unquote(Macro.escape(template)), unquote(values))
          end

        prepared ->
          quote do
            Lua.Fragment.Prepared.fill(unquote(Macro.escape(template)), unquote(Macro.escape(prepared)), unquote(values))
          end
      end
    end
  end

  defmacro sigil_LUA(code, modifiers) do
    raise ArgumentError,
          "~LUA takes a string literal and no modifier other than c or p, received: " <>
            "#{Macro.to_string(code)} with #{inspect(modifiers)}"
  end

  # From a line and column of a sigil's text to the column of the Elixir file.
  # A heredoc's lines are indented; other sigils start after `~LUA` and the
  # delimiter, and their later lines at the start of the file's.
  defp template_column(meta) do
    case meta[:indentation] do
      nil -> fn line, at -> if line == 1, do: (meta[:column] || 1) + 4 + at, else: at end
      indentation -> fn _line, at -> indentation + at end
    end
  end

  # A template without holes: a chunk, or a fragment when it is one expression or
  # a piece that only a program around it completes, such as a loop's `break`.
  # With `c` it has to be a chunk.
  defp constant_template(text, site, whole_program?) do
    %{file: file, first_line: first_line} = site

    case Lua.Parser.parse_structured(text, snippet: true) do
      {:ok, ast} ->
        block = Template.locate(ast.block, file, first_line)

        case Lua.Compiler.compile(ast, source: "<eval>") do
          {:ok, prototype} ->
            %Lua.Chunk{prototype: prototype, ast: block}

          {:error, message} ->
            # a `goto` to a label that the program around it will have
            if not whole_program? and to_string(message) =~ "no visible label",
              do: %Lua.Fragment{kind: :block, ast: block},
              else: Template.compile_error!(site, to_string(message))
        end

      {:error, _} when whole_program? ->
        Template.syntax_error!(text, [], site)

      {:error, _} ->
        with {:ok, tokens} <- Lua.Lexer.tokenize_snippet(text),
             {:ok, kind, ast} <- Lua.Parser.parse_template(tokens) do
          %Lua.Fragment{kind: kind, ast: Template.locate(ast, file, first_line)}
        else
          _ -> Template.syntax_error!(text, [], site)
        end
    end
  end

  @doc """
  Sandboxes the given path, swapping out the implementation with
  a function that raises when called

      iex> lua = Lua.sandbox(Lua.new(), [:string, :rep])
      iex> {[false, message], _lua} = Lua.eval!(lua, "return pcall(string.rep, 'x', 3)")
      iex> message
      "Lua runtime error: string.rep(_, _) is sandboxed"

  This is for a state you already have, and for a function of your own that you
  set with `set!/3`. To choose what a new state allows, use `Lua.Sandbox`.
  """
  @spec sandbox(t(), [atom() | String.t()]) :: t()
  def sandbox(lua, path) do
    before = lua.state

    lua =
      set!(lua, path, fn args ->
        raise Lua.RuntimeException,
              "#{Util.format_function(path, Enum.count(args))} is sandboxed"
      end)

    lua = block_docs(lua, before, path)

    # Kept so that the docs can tell this stand-in from a function a host set.
    stub = Lua.Doc.value_at(lua.state, Enum.map(List.wrap(path), &to_string/1))

    # Kept as given, and worked out only when a host asks `Lua.Sandbox.of/1`.
    {started_as, paths} = lua.state.cold.sandbox
    cold = lua.state.cold
    cold = %{cold | sandbox: {started_as, [path | paths]}, sandbox_stubs: [stub | cold.sandbox_stubs]}
    %{lua | state: %{lua.state | cold: cold}}
  end

  # A state with no API loaded, as every template is, has no docs to mark.
  defp block_docs(%{state: %{cold: %{apis: []}}} = lua, _before, _path), do: lua

  defp block_docs(%{state: %{cold: cold} = state} = lua, before, path) do
    apis = Lua.Doc.block(cold.apis, before, state, Enum.map(List.wrap(path), &to_string/1))
    %{lua | state: %{state | cold: %{cold | apis: apis}}}
  end

  @doc """
  Sets the path patterns that the VM will look in when requiring Lua scripts. For example,
  if you store Lua files in your application's priv directory:

      iex> lua = Lua.new(sandbox: Lua.Sandbox.allow("require"))
      iex> lua = Lua.set_lua_paths(lua, ["myapp/priv/lua/?.lua", "myapp/lua/?/init.lua"])
      iex> {[path], _lua} = Lua.eval!(lua, "return package.path")
      iex> path
      "myapp/priv/lua/?.lua;myapp/lua/?/init.lua"

  Now you can use the [Lua require](https://www.lua.org/pil/8.1.html) function to import
  these scripts. `Lua.Sandbox.require_from/2` allows `require` and sets the
  patterns in one step, when the state is made.

  ## What a script can reach

  These patterns are the only places `require` looks for files. Without a call
  to this function it finds no file at all, and only the standard libraries,
  `package.preload` and what a searcher in `package.searchers` supplies can be
  required. A script cannot widen the file search: it reads its copy of the
  patterns in `package.path`, and assigning that, `package.cpath` or the whole
  `package` table changes nothing about where the file searcher looks.

  A module name is turned into a file path by replacing each `.` with `/` and
  putting the result where the pattern has `?`. A name with a `/`, a `\\` or a
  NUL byte, or with an empty part (a leading, trailing or doubled `.`), matches
  no file, so no name leads out of the directory a pattern names. Symlinks
  inside those directories are followed, wherever they point.

  Choose the patterns with that in mind: every file they can match is one a
  script can run, and a file that fails to parse is quoted in the error the
  script receives. `"?.lua"` offers every `.lua` file under the current
  directory.

  > #### Warning {: .warning}
  > `Lua.set_lua_paths/2` raises when `require` is sandboxed, as it is by default.
  > Make the state with `Lua.Sandbox.allow("require")` or `Lua.Sandbox.require_from/2`.
  """
  @spec set_lua_paths(t(), [String.t()] | String.t()) :: t()
  def set_lua_paths(%__MODULE__{} = lua, paths) when is_list(paths) do
    set_lua_paths(lua, Enum.join(paths, ";"))
  end

  def set_lua_paths(%__MODULE__{} = lua, paths) when is_binary(paths) do
    # The copy scripts read. It raises when `package` is sandboxed.
    lua = set!(lua, ["package", "path"], paths)

    %{lua | state: %{lua.state | cold: %{lua.state.cold | module_paths: paths}}}
  end

  @doc """
  Sets a table value in Lua. Nested keys will allocate
  intermediate tables

      iex> Lua.set!(Lua.new(), [:hello], "World")

  It can also set nested values

      iex> Lua.set!(Lua.new(), [:a, :b, :c], [])

  These table values are availble in Lua scripts

      iex> lua = Lua.set!(Lua.new(), [:a, :b, :c], "nested!")
      iex> {result, _} = Lua.eval!(lua, "return a.b.c")
      iex> result
      ["nested!"]

  `Lua.set!/3` can also be used to expose Elixir functions

      iex> lua = Lua.set!(Lua.new(), [:sum], fn args -> [Enum.sum(args)] end)
      iex> {[10], _lua} = Lua.eval!(lua, "return sum(1, 2, 3, 4)")


  Functions can also take a second argument for the state of Lua

      iex> lua =
      ...>   Lua.set!(Lua.new(), [:set_count], fn args, state ->
      ...>     {[], Lua.set!(state, :count, Enum.count(args))}
      ...>   end)
      iex> {[3], _} = Lua.eval!(lua, "set_count(1, 2, 3); return count")

  A value which is a reference must come from `lua`, or from a state it came
  from. Never set one made by another state, another fork included: a script
  could read and change a table it was never given. Decode it there and pass the
  data instead. The same holds for what the function returns, as values or as an
  error. See
  [References belong to one state](#module-references-belong-to-one-state).
  """
  @spec set!(t(), atom() | String.t() | [atom() | String.t()], term()) :: t()
  def set!(%__MODULE__{}, [], _) do
    raise Lua.RuntimeException, "Lua.set!/3 cannot have empty keys"
  end

  def set!(%__MODULE__{} = lua, keys, func) when is_function(func, 1) or is_function(func, 2) do
    keys = keys |> List.wrap() |> to_writable_path!()
    {function_name, scope} = List.pop_at(keys, -1)

    {wrapped, state} = wrap_callback(func, lua.state, lua.measured, function_name, scope, true)

    state = do_set_nested(state, keys, wrapped)
    %{lua | state: state}
  rescue
    e in [RuntimeError] -> reraise wrap_error(e, lua), __STACKTRACE__
  end

  def set!(%__MODULE__{} = lua, keys, value) do
    keys = keys |> List.wrap() |> to_writable_path!()
    value = Display.unwrap(value)
    {function_name, scope} = List.pop_at(keys, -1)

    {encoded, state} =
      if Util.encoded?(value) do
        {value, lua.state}
      else
        encode_value!(value, lua.state, &wrap_callback(&1, &2, lua.measured, function_name, scope))
      end

    state = do_set_nested(state, keys, encoded)
    %{lua | state: state}
  rescue
    e in [RuntimeError] -> reraise wrap_error(e, lua), __STACKTRACE__
  end

  # Sets a value at a nested key path, auto-allocating intermediate tables
  defp do_set_nested(state, [key], value) do
    State.set_global(state, key, value)
  end

  defp do_set_nested(state, [first | rest], value) do
    # Get or allocate the table at the first key
    case State.get_global(state, first) do
      {:tref, _} = tref ->
        state = set_in_table(state, tref, rest, value)
        state

      nil ->
        # Allocate intermediate table and recurse
        {tref, state} = State.alloc_table(state)
        state = State.set_global(state, first, tref)
        set_in_table(state, tref, rest, value)

      _other ->
        raise Lua.RuntimeException,
              {:lua_error, {:illegal_index, nil, Enum.join([first | rest], ".")}, state}
    end
  end

  # Sets a value inside nested tables, creating intermediates as needed
  defp set_in_table(state, tref, [key], value) do
    State.update_table(state, tref, fn table -> Table.put(table, key, value) end)
  end

  defp set_in_table(state, tref, [key | rest], value) do
    table = State.get_table(state, tref)

    case Map.get(table.data, key) do
      {:tref, _} = child_tref ->
        set_in_table(state, child_tref, rest, value)

      nil ->
        {child_tref, state} = State.alloc_table(state)

        state =
          State.update_table(state, tref, fn table -> Table.put(table, key, child_tref) end)

        set_in_table(state, child_tref, rest, value)

      _other ->
        raise Lua.RuntimeException,
              {:lua_error, {:illegal_index, nil, Enum.join([key | rest], ".")}, state}
    end
  end

  @doc """
  Gets a table value in Lua

      iex> state = Lua.set!(Lua.new(), [:hello], "world")
      iex> Lua.get!(state, [:hello])
      "world"

  When a value doesn't exist, it returns nil

      iex> Lua.get!(Lua.new(), [:nope])
      nil

  It can also get nested values

      iex> state = Lua.set!(Lua.new(), [:a, :b, :c], "nested")
      iex> Lua.get!(state, [:a, :b, :c])
      "nested"

  ### Options
  * `:decode` - (default `true`) - By default, values are decoded
  """
  @spec get!(t(), [atom() | String.t()], keyword()) :: term()
  def get!(%__MODULE__{state: state} = lua, keys, opts \\ []) when is_list(keys) do
    opts = Keyword.validate!(opts, decode: true)

    keys = to_lua_path(keys)
    value = do_get_nested(state, keys)

    if opts[:decode] do
      Value.decode(value, state)
    else
      value
    end
  rescue
    e in [RuntimeError] -> reraise wrap_error(e, lua), __STACKTRACE__
  end

  defp do_get_nested(state, [key]) do
    State.get_global(state, key)
  end

  defp do_get_nested(state, [first | rest]) do
    case State.get_global(state, first) do
      {:tref, _} = tref ->
        get_in_table(state, tref, rest)

      nil ->
        raise Lua.RuntimeException,
              {:lua_error, {:illegal_index, nil, Enum.join([first | rest], ".")}, state}

      _other ->
        raise Lua.RuntimeException,
              {:lua_error, {:illegal_index, nil, Enum.join([first | rest], ".")}, state}
    end
  end

  defp get_in_table(state, tref, [key]) do
    table = State.get_table(state, tref)
    Map.get(table.data, key)
  end

  defp get_in_table(state, tref, [key | rest]) do
    table = State.get_table(state, tref)

    case Map.get(table.data, key) do
      {:tref, _} = child_tref ->
        get_in_table(state, child_tref, rest)

      nil ->
        raise Lua.RuntimeException,
              {:lua_error, {:illegal_index, nil, Enum.join([key | rest], ".")}, state}

      _other ->
        raise Lua.RuntimeException,
              {:lua_error, {:illegal_index, nil, Enum.join([key | rest], ".")}, state}
    end
  end

  @doc """
  Evaluates the Lua script, returning any returned values and the updated
  Lua environment

      iex> {[42], _} = Lua.eval!(Lua.new(), "return 42")


  `eval!/2` can also evaluate chunks by passing instead of a script. As a
  performance optimization, it is recommended to call `load_chunk!/2` if you
  will be executing a chunk many times, but it is not necessary.

      iex> {[4], _} = Lua.eval!(~LUA[return 2 + 2]c)


  ### Options
  * `:decode` - (default `true`) By default, all values returned from Lua scripts are decoded.
                This may not be desirable if you need to modify a table reference or access a function call.
                Pass `decode: false` as an option to return encoded values
  * `:source` - (default `"<eval>"`) Source name attached to the compiled chunk. Surfaces in
                runtime errors as `at <source>:<line>:` and in stack traces. Pick a name that
                identifies where this script came from (e.g. `"my_script.lua"`). When the script
                is a pre-compiled `t:Lua.Chunk.t/0`, `:source` is accepted but ignored — the
                chunk already carries the source name it was compiled with.
  * `:args` - (default `[]`) Values the script reads with `...`, encoded as
              `call_function/3` encodes its arguments. A script compiled once
              with `load_chunk!/2` can run with different values:

                  iex> {chunk, lua} = Lua.load_chunk!(Lua.new(), "local a, b = ... return a + b")
                  iex> {values, _lua} = Lua.eval!(lua, chunk, args: [40, 2])
                  iex> values
                  [42]

  """
  @spec eval!(script()) :: {[term()], t()}
  @spec eval!(t() | script(), script() | keyword()) :: {[term()], t()}
  @spec eval!(t(), script(), keyword()) :: {[term()], t()}
  def eval!(script) do
    eval!(new(), script, [])
  end

  def eval!(script, opts)
      when is_binary(script) or is_struct(script, Lua.Chunk) or is_struct(script, Lua.Fragment) or
             is_struct(script, Lua.Program) or is_list(script) do
    eval!(new(), script, opts)
  end

  def eval!(%__MODULE__{} = lua, script) do
    eval!(lua, script, [])
  end

  def eval!(%__MODULE__{} = lua, script, opts) when is_binary(script) do
    # Before the rescues: a bad option is the caller's mistake, not the script's.
    check_args!(Keyword.get(opts, :args, []))
    eval_source!(lua, script, opts)
  end

  def eval!(%__MODULE__{} = lua, %Lua.Program{} = program, opts), do: eval!(lua, checked_chunk!(lua.state, program), opts)

  def eval!(%__MODULE__{} = lua, pieces, opts) when is_list(pieces), do: eval!(lua, Lua.Fragment.fragment!(pieces), opts)

  # A fragment is compiled from its tree, so error lines are its templates' own.
  def eval!(%__MODULE__{} = lua, %Lua.Fragment{} = fragment, opts) do
    {source, opts} = Keyword.pop(opts, :source)
    eval!(lua, Lua.Fragment.to_chunk(fragment, source, lua.state.cold), opts)
  end

  def eval!(%__MODULE__{} = lua, %Lua.Chunk{} = chunk, opts) do
    check_args!(Keyword.get(opts, :args, []))
    eval_compiled!(lua, chunk, opts)
  end

  @doc """
  The non-raising variant of `eval!/3`

  Returns `{:ok, values, lua}`, or `{:error, exception, lua}` when the script
  fails, as `call_function/3` does.

      iex> {:ok, [42], _lua} = Lua.eval(Lua.new(), "return 42")

  It takes the same scripts and options as `eval!/3`, and `values` are the
  values `eval!/3` would return.

  ## Errors

  The state returned with an error keeps what the script did before it failed,
  and can be used for further calls. A value raised with `error` is on
  `exception.value`. A table is still a reference there, so decode it with the
  returned state:

      iex> {:error, exception, lua} = Lua.eval(Lua.new(), ~LUA[error({code = "forbidden"})])
      iex> Lua.decode!(lua, exception.value)
      [{"code", "forbidden"}]

  `exception` is a `Lua.CompilerException` when the script cannot be parsed or
  compiled, in which case nothing ran and the state is the one passed in. A
  host function that evaluates source which does not compile also ends in a
  `Lua.CompilerException`; the script had then already started, and what it did
  before the error is kept.
  Otherwise it is a `Lua.RuntimeException` with the same message, `:line` and
  `:source` as the one `eval!/3` raises. That includes a host function which
  raised, and a script stopped by `:max_instructions`, a deadline or a memory
  limit. See `call_function/3` for the fields to read.

      iex> {:error, %Lua.CompilerException{}, _lua} = Lua.eval(Lua.new(), "return (")

  Instructions spent before an error stay spent in the evaluation they were
  spent in, and the next call from the host starts with a full budget again. A
  deadline that passed stays passed until `set_deadline/2` is called again.

  An option that `eval!/3` does not accept raises an `ArgumentError`.
  """
  @spec eval(t(), script(), keyword()) ::
          {:ok, [term()], t()} | {:error, Lua.RuntimeException.t() | Lua.CompilerException.t(), t()}
  def eval(%__MODULE__{} = lua, script, opts \\ [])
      when is_binary(script) or is_struct(script, Lua.Chunk) or is_struct(script, Lua.Fragment) or
             is_struct(script, Lua.Program) or is_list(script) do
    # A list of pieces is one fragment; a list of anything else raises here.
    script = if is_list(script), do: Lua.Fragment.fragment!(script), else: script

    # Outside the rescues below: a bad option is the caller's mistake, not the script's.
    opts = Keyword.validate!(opts, decode: true, source: if(is_binary(script), do: "<eval>"), args: [])
    args = check_args!(opts[:args])
    lua = forget_file_error(lua)

    try do
      chunk = eval_chunk(lua.state, script, opts[:source])
      {proto, state} = with_args(lua, lua.state, current_prototype(chunk), args)
      {chunk, proto, %{lua | state: state}}
    rescue
      e -> finish_call(lua, {:error, e, lua.state})
    else
      {chunk, proto, lua} ->
        with {:error, error, lua} <- eval_protected(lua, proto, opts[:decode]) do
          {:error, Lua.Fragment.locate_error(error, chunk), lua}
        end
    end
  end

  defp eval_source!(%__MODULE__{state: state} = lua, script, opts) do
    opts = Keyword.validate!(opts, decode: true, source: "<eval>", args: [])

    proto = compile_source!(state, script, opts[:source])
    {proto, state} = with_args(lua, state, proto, opts[:args])
    {results, saved, wrapped} = run_prototype(state, proto, opts[:decode])

    {wrapped, %{lua | state: collect_after_call(lua, saved, results)}}
  rescue
    e in [Lua.RuntimeException, Lua.CompilerException] ->
      reraise pass_through(e, lua), __STACKTRACE__

    # Library bug, not a Lua program error — keep the full Elixir
    # stack so the failing internal call site is visible.
    e in [InternalError] ->
      reraise wrap_error(e, lua), __STACKTRACE__

    # Pass the VM exception itself (not just its message) so the
    # `Lua.RuntimeException.exception/1` clause for arbitrary exceptions
    # picks up `:line`, `:source`, and `:call_stack`.
    e in [RuntimeError, TypeError, AssertionError] ->
      reraise wrap_error(e, lua), prune_lua_internals(__STACKTRACE__, lua.debug)

    e ->
      reraise wrap_error(e, lua), prune_lua_internals(__STACKTRACE__, lua.debug)
  end

  defp eval_compiled!(%__MODULE__{state: state} = lua, chunk, opts) do
    # `:source` is accepted for symmetry with the string clause but ignored: a
    # chunk was already compiled with its source name baked into the prototype,
    # and that name wins. Pass `:source` at `load_chunk!/2`/compile time to set it.
    opts = Keyword.validate!(opts, decode: true, source: nil, args: [])
    {proto, state} = with_args(lua, state, current_prototype(chunk), opts[:args])

    {results, saved, wrapped} = run_prototype(state, proto, opts[:decode])

    {wrapped, %{lua | state: collect_after_call(lua, saved, results)}}
  rescue
    e in [Lua.RuntimeException, Lua.CompilerException] ->
      reraise e |> pass_through(lua) |> Lua.Fragment.locate_error(chunk), __STACKTRACE__

    # Library bug, not a Lua program error — keep the full Elixir
    # stack so the failing internal call site is visible.
    e in [InternalError] ->
      reraise wrap_error(e, lua), __STACKTRACE__

    # Pass the VM exception itself (not just its message) so the
    # `Lua.RuntimeException.exception/1` clause for arbitrary exceptions
    # picks up `:line`, `:source`, and `:call_stack`.
    e in [RuntimeError, TypeError, AssertionError] ->
      reraise e |> wrap_error(lua) |> Lua.Fragment.locate_error(chunk), prune_lua_internals(__STACKTRACE__, lua.debug)

    e ->
      reraise e |> wrap_error(lua) |> Lua.Fragment.locate_error(chunk), prune_lua_internals(__STACKTRACE__, lua.debug)
  end

  defp check_args!(args) when is_list(args), do: args
  defp check_args!(args), do: raise(ArgumentError, "the :args option takes a list, got: #{inspect(args)}")

  # The arguments of a script, which it reads with `...`.
  defp with_args(_lua, state, proto, []), do: {proto, state}

  defp with_args(%__MODULE__{measured: hint}, state, proto, args) when is_list(args) do
    if Util.list_encoded?(args) do
      {%{proto | varargs: args}, state}
    else
      case encode_arguments(args, state, hint) do
        {:ok, args, state} -> {%{proto | varargs: args}, state}
        {:error, exception} -> raise exception
      end
    end
  end

  # The same protected-call boundary as `call_function/3`, around a whole chunk.
  defp eval_protected(%__MODULE__{state: state} = lua, proto, decode?) do
    save_on_exit(state, fn -> Lua.VM.execute(proto, state) end)
  rescue
    e ->
      # A top-level evaluation starts a fresh budget, as `Lua.VM.execute/2` does.
      entry = if state.running, do: state, else: %{state | instruction_count: 0}

      eval_error(lua, e, entry)
  else
    {:ok, results, new_state} ->
      try do
        present_results(results, new_state, decode?)
      rescue
        e -> eval_error(lua, e, new_state)
      else
        values ->
          case save_files(new_state) do
            {:ok, saved} -> {:ok, values, %{lua | state: collect_after_call(lua, saved, results)}}
            {:error, message, saved} -> {:error, lost(message), %{lua | state: collect_after_call(lua, saved, results)}}
          end
      end
  end

  # The script's own error is the one to report, also when saving fails too.
  defp eval_error(lua, exception, state) do
    {:error, exception, lua_after} = finish_call(lua, {:error, exception, state})

    {:error, exception, %{lua_after | state: collect_after_call(lua, keep_saved(lua_after.state), exception)}}
  end

  # Runs a chunk for `eval!` and saves what it wrote. A state has files from when
  # it is made or never. Without them a short chunk is not to pay for the work
  # that would find there is nothing to save, which shows in a measurement.
  defp run_prototype(%State{cold: %{files: nil}} = state, proto, decode?) do
    {:ok, results, new_state} = Lua.VM.execute(proto, state)
    {results, new_state, present_results(results, new_state, decode?)}
  end

  defp run_prototype(state, proto, decode?) do
    entry = Files.begin(state)
    {:ok, results, new_state} = save_on_raise(entry, fn -> Lua.VM.execute(proto, entry) end)
    # Saved first, as turning the values into Elixir terms can raise too.
    saved = save_files!(new_state)
    {results, saved, present_results(results, saved, decode?)}
  end

  # `file_error/1` speaks of what has run since the last evaluation started.
  defp forget_file_error(%__MODULE__{state: state} = lua), do: %{lua | state: Files.begin(state)}

  # What a script left unsaved in an open file is saved when control comes back
  # to the host. Inside a host function the script is still running, and it is
  # left alone.
  defp save_files(%State{cold: %{files: nil}} = state), do: {:ok, state}
  defp save_files(%State{running: true} = state), do: {:ok, state}
  defp save_files(state), do: Files.save(state)

  defp save_files!(state) do
    case save_files(state) do
      {:ok, state} -> state
      {:error, message, _state} -> raise lost(message)
    end
  end

  defp keep_saved(state) do
    case save_files(state) do
      {:ok, state} -> state
      {:error, _message, state} -> state
    end
  end

  # What a script wrote is saved however it ends, so that a file it emptied to
  # write does not stay empty. An error carries the state it was raised in.
  defp save_on_raise(entry, fun) do
    save_on_exit(entry, fun)
  rescue
    e ->
      keep_saved(ProtectedCall.unwind(entry, e))
      reraise e, __STACKTRACE__
  end

  # One state is saved for one way out. An exception has its own, see
  # `save_on_raise/2`, and this saves for a `throw` or an `exit` only, which
  # goes on as it was, its files in the stack trace, see `Lua.VM.Files.carry/4`.
  # A call made from inside a script leaves it there for the one outside.
  # A state has files from when it is made or never, so without them there is
  # nothing to save and no stack trace to read.
  defp save_on_exit(%State{cold: %{files: nil}}, fun), do: fun.()

  defp save_on_exit(entry, fun) do
    fun.()
  catch
    kind, reason ->
      case Files.carried(__STACKTRACE__) do
        {raised, stacktrace} when not entry.running ->
          if raised && kind != :error, do: keep_saved(Files.adopt(entry, raised))
          :erlang.raise(kind, reason, stacktrace)

        _ ->
          :erlang.raise(kind, reason, __STACKTRACE__)
      end
  end

  defp lost({message, cause}) do
    %{Lua.RuntimeException.exception(RuntimeError.exception(value: message)) | cause: cause}
  end

  defp eval_chunk(state, script, source) when is_binary(script),
    do: %Lua.Chunk{prototype: compile_source!(state, script, source)}

  defp eval_chunk(_state, %Lua.Chunk{} = chunk, _source), do: chunk
  defp eval_chunk(state, %Lua.Program{} = program, _source), do: checked_chunk!(state, program)

  defp eval_chunk(state, %Lua.Fragment{} = fragment, source) do
    Lua.Fragment.to_chunk(fragment, source, state.cold)
  rescue
    error in [Error] -> reraise compile_error(error), __STACKTRACE__
  end

  defp compile_error(%Error{} = error) do
    %Lua.CompilerException{errors: [Exception.message(error)], file: error.file, line: error.line}
  end

  # A program's text is often built from data, so it is measured against the
  # state that runs it.
  defp checked_chunk!(%State{} = state, %Lua.Program{source: source, chunk: chunk, depth: depth}) do
    with {:error, msg} <- Limits.check_source_size(byte_size(source), state.cold.max_source_bytes) do
      raise Lua.CompilerException, msg
    end

    Lua.Fragment.check_nesting!(source, depth, state.cold.max_nesting_depth)
    chunk
  end

  defp compile_source!(%State{} = state, script, source) do
    with {:error, msg} <- Limits.check_source_size(byte_size(script), state.cold.max_source_bytes) do
      raise Lua.CompilerException, msg
    end

    case Lua.Parser.parse_structured(script, max_nesting_depth: state.cold.max_nesting_depth) do
      {:ok, ast} ->
        case Lua.Compiler.compile(ast, source: source) do
          {:ok, proto} -> proto
          {:error, msg} -> raise Lua.CompilerException, msg
        end

      {:error, parse_errors} ->
        raise Lua.CompilerException, {:parse_errors, parse_errors, script}
    end
  end

  defp present_results(results, state, decode?) do
    decoded = if decode?, do: Value.decode_list(results, state), else: results

    Display.wrap_results(decoded, state, decode?)
  end

  # A chunk that a release before 1.2.0 compiled, read back from storage, has no
  # `:format` key at all.
  defp current_prototype(%Lua.Chunk{prototype: proto} = chunk) do
    case Map.get(chunk, :format) do
      nil ->
        Lua.Compiler.Bytecode.upgrade(proto)

      format when format in [2, 3] ->
        proto

      format ->
        raise ArgumentError,
              "this chunk is in format #{inspect(format)}, which this version of :lua cannot run; " <>
                "compile it again from its source"
    end
  end

  defp wrap_error(exception, %__MODULE__{state: state}) do
    wrapper = exception |> Lua.RuntimeException.exception() |> strip_for(state)

    wrapper =
      case exception do
        %{__lua_origin__: origin} -> %{wrapper | origin: origin}
        _ -> wrapper
      end

    ProtectedCall.carry_over(wrapper, exception, state)
  end

  # Takes the VM state off an exception on its way out of a call on `state`. A
  # call made from inside a running evaluation is not the last stop, so it leaves
  # the rest of a wrapped chain to the outermost call.
  defp strip_for(exception, %State{running: true}), do: ProtectedCall.strip_outer_state(exception)
  defp strip_for(exception, %State{}), do: ProtectedCall.strip_state(exception)

  # Raised by a host function or `load` inside a nested evaluation: the error is
  # still inside the running script, and an enclosing `pcall` continues with the
  # writes of this one. The host can keep the exception and raise it anywhere,
  # so the state goes where only `ProtectedCall.leave_callback/3` adopts it.
  defp pass_through(%Lua.RuntimeException{} = exception, %__MODULE__{state: %State{running: true} = state}) do
    ProtectedCall.carry_over(ProtectedCall.strip_outer_state(exception), exception, state)
  end

  # An exception that is already host-facing keeps its type, but not the VM
  # state the executor put on it.
  defp pass_through(exception, %__MODULE__{state: state}) do
    ProtectedCall.carry_over(ProtectedCall.strip_state(exception), exception, state)
  end

  # Internal-namespace prefixes whose frames are noise to a Lua program
  # author. We match exact module prefixes (with a trailing dot) so a
  # user's own `Lua.MyApp.Something` is never collateral damage. The
  # top-level `Lua.` API surface (e.g. `Lua.eval!/3`) is preserved.
  @internal_module_prefixes [
    "Elixir.Lua.VM.",
    "Elixir.Lua.Compiler.",
    "Elixir.Lua.Parser.",
    "Elixir.Lua.Lexer."
  ]

  # Removes internal executor / compiler / parser / lexer frames from a
  # rescued stacktrace so the user sees only frames they can act on:
  # their own call site and the public `Lua.eval!` boundary.
  #
  # When `debug` is `true` (set via `Lua.new(debug: true)`), pruning is
  # skipped so the full internal stack is visible for library debugging.
  defp prune_lua_internals(stacktrace, debug) do
    if debug do
      stacktrace
    else
      Enum.reject(stacktrace, &internal_frame?/1)
    end
  end

  defp internal_frame?({mod, _fun, _arity, _loc}) when is_atom(mod) do
    internal_module?(mod)
  end

  defp internal_frame?({mod, _fun, _arity, _loc, _meta}) when is_atom(mod) do
    internal_module?(mod)
  end

  defp internal_frame?(_), do: false

  defp internal_module?(mod) do
    mod_str = Atom.to_string(mod)
    Enum.any?(@internal_module_prefixes, &String.starts_with?(mod_str, &1))
  end

  @doc """
  Parses a chunk of Lua code into a `t:Lua.Chunk.t/0`, which then can
  be loaded via `load_chunk!/2` or run via `eval!`.

  This function is particularly useful for checking Lua code for syntax
  erorrs and warnings at runtime. If you would like to just load a chunk,
  use `load_chunk!/1` instead.

      iex> {:ok, %Lua.Chunk{}} = Lua.parse_chunk("local foo = 1")

  It takes every `t:script/0`. A fragment of statements is assembled and
  compiled, and a program or chunk is compiled already:

      iex> import Lua
      iex> {:ok, %Lua.Chunk{}} = Lua.parse_chunk(~LUA[return \#{1}])

  Errors found during parsing are returned as a `Lua.CompilerException`. Call
  `Exception.message/1` to render them, or read the formatted list off its
  `:errors` field:

      iex> {:error, %Lua.CompilerException{} = error} = Lua.parse_chunk("local foo =;")
      iex> [msg] = error.errors
      iex> msg =~ "Expected expression"
      true

  """
  @spec parse_chunk(script()) :: {:ok, Lua.Chunk.t()} | {:error, Lua.CompilerException.t()}
  def parse_chunk(code) when is_binary(code), do: parse_chunk(code, [])
  def parse_chunk(%Lua.Chunk{} = chunk), do: {:ok, chunk}
  def parse_chunk(%Lua.Program{chunk: chunk}), do: {:ok, chunk}

  def parse_chunk(pieces) when is_list(pieces), do: parse_chunk(Lua.Fragment.fragment!(pieces))

  def parse_chunk(%Lua.Fragment{} = fragment) do
    {:ok, Lua.Fragment.to_chunk(fragment, nil, %{max_source_bytes: :infinity, max_nesting_depth: :infinity})}
  rescue
    e in [Lua.CompilerException] -> {:error, e}
    e in [Error] -> {:error, compile_error(e)}
  end

  defp parse_chunk(code, parse_opts) do
    case Lua.Parser.parse_structured(code, parse_opts) do
      {:ok, ast} ->
        case Lua.Compiler.compile(ast) do
          {:ok, proto} ->
            {:ok, %Lua.Chunk{prototype: proto}}

          {:error, msg} ->
            {:error, Lua.CompilerException.exception(msg)}
        end

      {:error, parse_errors} ->
        {:error, Lua.CompilerException.exception({:parse_errors, parse_errors, code})}
    end
  end

  @doc """
  Loads string or `t:Lua.Chunk.t/0` into state so that it can be
  evaluated via `eval!/2`

  Strings can be loaded as chunks, which are parsed and loaded

      iex> {%Lua.Chunk{}, %Lua{}} = Lua.load_chunk!(Lua.new(), "return 2 + 2")

  Or a pre-compiled chunk can be loaded as well. In the old Luerl-backed implementation,
  loaded chunks were marked as loaded so they wouldn't be re-loaded on each `eval!/2` call.
  With the new VM, chunks hold a compiled prototype and don't need a separate loading step.

      iex> {%Lua.Chunk{}, %Lua{}} = Lua.load_chunk!(Lua.new(), ~LUA[return 2 + 2]c)
  """
  @spec load_chunk!(t(), script()) :: {Lua.Chunk.t(), t()}
  def load_chunk!(%__MODULE__{} = lua, code) when is_binary(code) do
    with {:error, msg} <- Limits.check_source_size(byte_size(code), lua.state.cold.max_source_bytes) do
      raise Lua.CompilerException, msg
    end

    case parse_chunk(code, max_nesting_depth: lua.state.cold.max_nesting_depth) do
      {:ok, chunk} -> {chunk, lua}
      {:error, %Lua.CompilerException{} = exception} -> raise exception
    end
  end

  def load_chunk!(%__MODULE__{} = lua, %Lua.Chunk{} = chunk) do
    {chunk, lua}
  end

  def load_chunk!(%__MODULE__{} = lua, %Lua.Program{} = program), do: {checked_chunk!(lua.state, program), lua}

  def load_chunk!(%__MODULE__{} = lua, pieces) when is_list(pieces), do: load_chunk!(lua, Lua.Fragment.fragment!(pieces))

  def load_chunk!(%__MODULE__{} = lua, %Lua.Fragment{} = fragment) do
    {Lua.Fragment.to_chunk(fragment, nil, lua.state.cold), lua}
  end

  @doc """
  Calls a function in Lua's state

      iex> {:ok, [ret], _lua} = Lua.call_function(Lua.new(), [:string, :lower], ["HELLO ROBERT"])
      iex> ret
      "hello robert"

      iex> lua = Lua.new()
      iex> lua = Lua.set!(lua, [:double], fn [val] -> [val * 2] end)
      iex> {:ok, [_ret], _lua} = Lua.call_function(lua, [:double], [5])

  References to functions can also be passed

      iex> {[ref], lua} = Lua.eval!(Lua.new(), "return string.lower", decode: false)
      iex> {:ok, [ret], _lua} = Lua.call_function(lua, ref, ["FUNCTION REF"])
      iex> ret
      "function ref"

      iex> {[ref], lua} = Lua.eval!(Lua.new(), "return function(x) return x end", decode: false)
      iex> {:ok, [ret], _lua} = Lua.call_function(lua, ref, [42])
      iex> ret
      42

  ## Arguments

  Arguments are encoded as `Lua.encode!/2` encodes them: a map becomes a table,
  and a struct what its `Lua.Encoder` implementation says. Values which are
  already encoded, such as table references, are passed as they are.

      iex> {[ref], lua} = Lua.eval!(Lua.new(), "return function(t) return t.name end", decode: false)
      iex> {:ok, [name], _lua} = Lua.call_function(lua, ref, [%{name: "Ada"}])
      iex> name
      "Ada"

  The function and every reference among the arguments must come from `lua`, or
  from a state it came from, never from another state or another fork. See
  [References belong to one state](#module-references-belong-to-one-state).

  ## Errors

  When the function raises, `call_function/3` returns `{:error, exception,
  lua}`, where `exception` is a `Lua.RuntimeException`. Read `:kind`
  (`:error | :type | :argument | :assertion | :internal`) to discriminate the
  failure, and `:original` to reach the internal VM exception. Render it
  yourself: `Exception.message/1` for a plain, single-line, log-safe string;
  `Lua.format_exception/1` for the rich report (location, stack trace,
  suggestions, ANSI on a TTY); or `Lua.RuntimeException.to_map/2` for structured
  data. The boundary does *not* pre-render — `:original` holds the raw VM
  exception.

      iex> {[ref], lua} = Lua.eval!(Lua.new(), "return function() error('boom') end", decode: false)
      iex> {:error, exception, _lua} = Lua.call_function(lua, ref, [])
      iex> Exception.message(exception) =~ "boom"
      true

  The raised Lua value is preserved on `:value` — exactly what `pcall` hands
  back inside Lua. `error(42)` carries `42`:

      iex> {[ref], lua} = Lua.eval!(Lua.new(), "return function() error(42) end", decode: false)
      iex> {:error, exception, _lua} = Lua.call_function(lua, ref, [])
      iex> exception.value
      42

  A table, userdata or function in `:value` is a reference into the returned
  state. Decode it with that state before you hand it to any other.

  """
  @spec call_function(t(), term(), [term()]) ::
          {:ok, [term()], t()} | {:error, Exception.t(), t()}
  # A call on a state with no files does none of the work for them: even the two
  # calls that would find there is nothing to do show in a small call.
  def call_function(%__MODULE__{state: %State{cold: %{files: nil}}} = lua, name, args) do
    case finish_call(lua, resolve_and_call(lua, name, args)) do
      {:ok, results, lua} ->
        {:ok, results, %{lua | state: collect_after_call(lua, lua.state, name, args, results)}}

      {:error, exception, lua} ->
        {:error, exception, %{lua | state: collect_after_call(lua, lua.state, name, args, exception)}}
    end
  end

  def call_function(%__MODULE__{} = lua, name, args) do
    lua = forget_file_error(lua)

    case finish_call(lua, save_on_exit(lua.state, fn -> resolve_and_call(lua, name, args) end)) do
      {:ok, results, lua} ->
        case save_files(lua.state) do
          {:ok, state} ->
            {:ok, results, %{lua | state: collect_after_call(lua, state, name, args, results)}}

          {:error, message, state} ->
            {:error, lost(message), %{lua | state: collect_after_call(lua, state, name, args, results)}}
        end

      {:error, exception, lua} ->
        {:error, exception, %{lua | state: collect_after_call(lua, keep_saved(lua.state), name, args, exception)}}
    end
  end

  # `call_function/3` is a programmatic protected-call boundary. Its `:error`
  # payload is always the public `Lua.RuntimeException`: the internal VM
  # exception is wrapped so callers pattern-match one type, read the raised Lua
  # value off `:value` and the category off `:kind`, and render with
  # `Exception.message/1`. In-Lua `pcall`/`xpcall` still project the raw §6.1
  # value inside the VM (`ProtectedCall.caught_value/1`); they never reach
  # this boundary.
  defp finish_call(%__MODULE__{} = lua, {:ok, results, new_state}) do
    {:ok, results, %{lua | state: new_state}}
  end

  # Already a host-facing exception (a nested eval, or a compiler error from
  # `load`) — carry it out unchanged rather than re-wrapping.
  defp finish_call(%__MODULE__{} = lua, {:error, %module{} = e, new_state})
       when module in [Lua.RuntimeException, Lua.CompilerException] do
    # A host function that raises this again must not lose the instruction tally.
    error = ProtectedCall.carry_over(strip_for(e, lua.state), e, lua.state)
    finish_error(lua, error, ProtectedCall.unwind(new_state, e))
  end

  defp finish_call(%__MODULE__{} = lua, {:error, e, new_state}) when is_exception(e) do
    # A host exception carries no `:state`, so the callee's writes and tally
    # are recovered here.
    finish_error(lua, wrap_error(e, lua), ProtectedCall.unwind(new_state, e))
  end

  # Defensive: every `resolve_and_call/3` error path yields an exception today.
  # If a bare Lua value ever reaches here, wrap it as an `error()` runtime
  # exception so the boundary's contract stays uniform.
  defp finish_call(%__MODULE__{} = lua, {:error, reason, new_state}) do
    exception = Lua.RuntimeException.exception(RuntimeError.exception(value: reason))
    {:error, exception, %{lua | state: new_state}}
  end

  defp finish_error(%__MODULE__{} = lua, %{value: value} = error, state) do
    {:error, %{error | value: ProtectedCall.resolvable(value, state)}, %{lua | state: state}}
  end

  defp finish_error(%__MODULE__{} = lua, error, state), do: {:error, error, %{lua | state: state}}

  # Resolves `name`/`func` to a callable and invokes it under protection.
  # Returns the raw `{:ok, results, new_state} | {:error, exception | reason,
  # new_state}` (bare `Lua.VM.State`s); callers reattach the state to `lua`.
  # On error the exception struct is carried out verbatim so each caller can
  # project it differently (terse value vs. rich raise).
  defp resolve_and_call(%__MODULE__{} = lua, %Display.Closure{ref: ref}, args) do
    resolve_and_call(lua, ref, args)
  end

  defp resolve_and_call(%__MODULE__{} = lua, %Display.NativeFunc{ref: ref}, args) do
    resolve_and_call(lua, ref, args)
  end

  defp resolve_and_call(%__MODULE__{} = lua, func, args) when is_tuple(func) do
    do_call_function(func, args, lua)
  end

  # `nil`, a boolean or a number is a value, not a name. A host function gets one
  # when a script passes it where a function is expected.
  defp resolve_and_call(%__MODULE__{} = lua, value, args) when is_nil(value) or is_boolean(value) or is_number(value) do
    do_call_function(value, args, lua)
  end

  defp resolve_and_call(%__MODULE__{} = lua, name, args) when is_function(name) do
    {ref, lua} = encode!(lua, name)
    do_call_function(ref, args, lua)
  end

  defp resolve_and_call(%__MODULE__{} = lua, name, args) do
    keys = name |> List.wrap() |> to_lua_path()
    func = do_get_nested(lua.state, keys)

    cond do
      is_tuple(func) ->
        do_call_function(func, args, lua)

      # Infinity and NaN are numbers held as atoms. They are also valid names,
      # so they are read as numbers only when no such name is defined.
      is_nil(func) and name in [:inf, :neg_inf, :nan] ->
        do_call_function(name, args, lua)

      true ->
        # Report the *name that was looked up* — not the resolved `nil` — and
        # reuse the VM's `attempt to call a <type> value (<namewhat> '<name>')`
        # phrasing so the programmatic boundary matches an in-Lua call.
        error = host_call_error(func, call_target_hint(name), lua.state)
        {:error, error, lua.state}
    end
  rescue
    # A table on the way to the name was freed by a collection.
    e in [RuntimeError] -> {:error, e, lua.state}
  end

  # Derives a `format_target_hint/1` tag from the name passed to
  # `call_function/3`. A bare name (`:foo` / `"foo"` / `[:foo]`) reads as a
  # global; a nested path (`[:string, :lower]`) attributes to the final field,
  # mirroring how Lua names the field it failed to resolve to a function.
  defp call_target_hint(name) do
    case List.wrap(name) do
      [] -> nil
      [single] -> {:global, to_string(single)}
      segments -> {:field, to_string(List.last(segments))}
    end
  end

  defp do_call_function({:native_func, _} = native, args, lua), do: encode_and_call(native, args, lua)
  defp do_call_function({:lua_closure, _, _} = closure, args, lua), do: encode_and_call(closure, args, lua)
  defp do_call_function({:compiled_closure, _, _} = closure, args, lua), do: encode_and_call(closure, args, lua)

  # A value that isn't one of the callable shapes above, e.g. a number or a
  # table or userdata reference. No name is available at this layer, so the
  # error is reported by type without a name hint.
  #
  # This is one place the programmatic boundary does *not* mirror the in-Lua
  # `:call` opcode: a table carrying a `__call` metamethod is reported as
  # "attempt to call a table value" here rather than invoking the metamethod.
  # `call_function/3` is a by-name function-call entry point, not a general
  # value-application path, so callable tables are out of scope (and the prior
  # implementation errored on them too).
  defp do_call_function(other, _args, %__MODULE__{state: state}) do
    {:error, host_call_error(other, nil, state), state}
  end

  defp host_call_error(value, name_hint, state),
    do: %{Executor.call_type_error(value, name_hint, state) | host_call: :unnamed}

  # A host function which called a non-function names itself on the error as it
  # leaves, in the message and as a frame. The innermost one does. `named?` is
  # false for a function found inside a value or returned by another, whose
  # `function_name` is not its own.
  #
  # The error is under one wrapper, or two if the function raised it again. No
  # deeper: walking the whole chain at every level of nested callbacks would be
  # quadratic in their depth.
  defp name_host_function(exception, scope, function_name, named?, wrappers \\ 2)

  defp name_host_function(%Lua.RuntimeException{original: original} = exception, scope, function_name, named?, wrappers)
       when wrappers > 0 do
    case name_host_function(original, scope, function_name, named?, wrappers - 1) do
      ^original -> exception
      named -> %{exception | original: named, value: named.value, call_stack: named.call_stack}
    end
  end

  defp name_host_function(%TypeError{host_call: :unnamed} = error, scope, function_name, true, _wrappers) do
    name = Enum.join(scope ++ [function_name], ".")

    call_stack =
      case Executor.current_position() do
        {nil, _source} -> error.call_stack
        {line, source} -> [%{source: source, line: line, name: name} | error.call_stack]
      end

    %{error | value: "#{error.value} (in host function '#{name}')", call_stack: call_stack, host_call: :named}
  end

  defp name_host_function(%TypeError{host_call: :unnamed} = error, _scope, _function_name, false, _wrappers),
    do: %{error | value: "#{error.value} (in a host function)", host_call: :named}

  defp name_host_function(exception, _scope, _function_name, _named?, _wrappers), do: exception

  # A host call into Lua is charged like a library callback: one instruction and
  # one level of `call_depth`. When no Lua is running on the state, this is a
  # top-level host call and starts a fresh budget, exactly as `eval!/2` does;
  # when Lua is running (a host function called by a script calling back in),
  # it keeps charging the running evaluation's tally and depth, so a script
  # cannot reset its own budget through a callback.
  defp charge_and_call(
         function,
         args,
         %State{max_instructions: :infinity, deadline: :infinity, max_call_depth: :infinity} = state
       ) do
    {results, new_state} = Executor.call_function_uncharged(function, args, %{state | running: true})
    {:ok, results, %{new_state | running: state.running}}
  rescue
    e -> {:error, e, %{recover_state(e, state) | running: state.running}}
  end

  defp charge_and_call(function, args, %State{running: running} = state) do
    entry = if running, do: state, else: %{state | instruction_count: 0, running: true}

    try do
      {results, new_state} = Executor.call_function_uncharged(function, args, State.charge_call!(entry))
      {:ok, results, %{new_state | call_depth: entry.call_depth, running: running}}
    rescue
      e -> {:error, e, %{recover_state(e, entry) | running: running}}
    end
  end

  # This is a protected-call boundary like pcall: trapping the error
  # unwinds control state, but heap effects the callee made before raising
  # are kept (Lua 5.3 §2.3). VM exceptions ferry the raise-time state out
  # on their `:state` field; anything else falls back to the entry state.
  defp recover_state(%{state: %State{} = raised}, entry), do: State.unwind_to(entry, raised)
  defp recover_state(_e, entry), do: entry

  @doc """
  The raising variant of `call_function/3`

  This is also useful for executing Lua function's inside of Elixir APIs

  ```elixir
  defmodule MyAPI do
    use Lua.API, scope: "example"

    deflua foo(value), state do
      Lua.call_function!(state, [:string, :lower], [value])
    end
  end
  ```
  """
  @spec call_function!(t(), term(), [term()]) :: {[term()], t()}
  def call_function!(%__MODULE__{state: %State{cold: %{files: nil}}} = lua, func, args) do
    case resolve_and_call(lua, func, args) do
      {:ok, ret, new_state} -> {ret, %{lua | state: collect_after_call(lua, new_state, func, args, ret)}}
      {:error, e, _new_state} when is_exception(e) -> raise wrap_error(e, lua)
      {:error, reason, new_state} -> raise Lua.RuntimeException, {:lua_error, reason, new_state}
    end
  end

  def call_function!(%__MODULE__{} = lua, func, args) do
    # Unlike `call_function/3`, the raising variant keeps the rich
    # `ErrorFormatter` render: re-raising the original VM exception through
    # `Lua.RuntimeException` runs `Exception.message/1` (the terminal renderer)
    # and copies its `:line` / `:source` / `:call_stack` onto the wrapper.
    lua = forget_file_error(lua)

    case save_on_exit(lua.state, fn -> resolve_and_call(lua, func, args) end) do
      {:ok, ret, new_state} ->
        {ret, %{lua | state: collect_after_call(lua, save_files!(new_state), func, args, ret)}}

      {:error, e, new_state} when is_exception(e) ->
        keep_saved(ProtectedCall.unwind(new_state, e))
        raise wrap_error(e, lua)

      {:error, reason, new_state} ->
        keep_saved(new_state)
        raise Lua.RuntimeException, {:lua_error, reason, new_state}
    end
  end

  # Automatic collection, for a state made with `gc: :auto`. Only the host entry
  # points call this, as they hand the state back: `Lua.VM.execute/2` is not one,
  # because `require` re-enters it. While Lua is running `running` is true and
  # nothing happens. `keep` is what the host is left holding from this
  # call. Both arities are inlined, so that a state which does not collect pays
  # for neither the call nor the list.
  @compile {:inline, collect_after_call: 3, collect_after_call: 5}
  defp collect_after_call(%{gc_auto?: false}, state, _keep), do: state

  defp collect_after_call(_lua, %State{running: false} = state, keep),
    do: state |> GC.collect(keep, :auto, :automatic) |> Files.sweep()

  defp collect_after_call(_lua, state, _keep), do: state

  defp collect_after_call(%{gc_auto?: false}, state, _, _, _), do: state
  defp collect_after_call(lua, state, a, b, c), do: collect_after_call(lua, state, [a, b, c])

  @doc """
  Returns the underlying VM tag tuple for a display struct returned by
  `Lua.eval!/2` in `decode: false` mode. Returns
  values unchanged if they are not display structs, so it is safe to
  apply unconditionally to any value flowing back from `eval`.

      iex> {[t], _lua} = Lua.eval!(Lua.new(), "return {1, 2, 3}", decode: false)
      iex> match?({:tref, _}, Lua.unwrap(t))
      true

      iex> {[c], _} = Lua.eval!(Lua.new(), "return function() end")
      iex> match?({:lua_closure, _, _}, Lua.unwrap(c)) or match?({:compiled_closure, _, _}, Lua.unwrap(c))
      true

      iex> Lua.unwrap(42)
      42

  Useful when you need to pass an `eval`-returned closure or table
  reference to a tool that expects the raw VM tag (for example, an
  internal helper or a custom `deflua`).

  > #### Tag tuples are not stable API {: .warning}
  > The `{:tref, _}`, `{:lua_closure, _, _}`, `{:compiled_closure, _, _}`, and
  > `{:native_func, _}` shapes returned here are VM internals and may change
  > between releases. Use the `Lua.API` guards (`is_table/1`, `is_lua_func/1`,
  > `is_erl_func/1`, `is_userdata/1`) to classify unwrapped values rather than
  > pattern-matching the tuples directly.
  """
  @spec unwrap(term()) :: term()
  defdelegate unwrap(value), to: Display

  @doc """
  Renders a `Lua.RuntimeException` or `Lua.CompilerException` as a rich,
  human-readable report — location, source context, stack trace, and
  suggestions — with ANSI color when `IO.ANSI.enabled?/0` is true.

  This is the terminal/REPL rendering used by `mix lua.eval`. For a plain,
  single-line message suitable for `Logger` and error trackers use
  `Exception.message/1`; for structured data (JSON, a UI) use the exception's
  `to_map/2`.

      iex> exception = Lua.RuntimeException.exception("boom")
      iex> Lua.format_exception(exception)
      "Lua runtime error: boom"
  """
  @spec format_exception(Lua.RuntimeException.t() | Lua.CompilerException.t()) :: String.t()
  def format_exception(%Lua.RuntimeException{} = exception), do: Lua.RuntimeException.format(exception)

  def format_exception(%Lua.CompilerException{} = exception), do: Lua.CompilerException.format(exception)

  @doc """
  Encodes a Lua value into its internal form

  A struct is encoded as its `Lua.Encoder` implementation says, at any depth,
  and raises without one.

  The atoms `:inf`, `:neg_inf` and `:nan` encode to Lua's infinity, negative
  infinity and NaN, and decode back to the same atoms. They are numbers in Lua,
  not the strings `"inf"` or `"nan"`, also as table keys. NaN may not be a table
  key, so a map with a `:nan` key cannot be encoded. See
  [Infinity and NaN](#module-infinity-and-nan).

      iex> {[math_type], _lua} = Lua.call_function!(Lua.new(), [:math, :type], [:inf])
      iex> math_type
      "float"

      <!-- Old Luerl implementation returned specific tref IDs: {encoded, _} = Lua.encode!(Lua.new(), %{a: 1}); encoded => {:tref, 14} -->

      iex> {encoded, _} = Lua.encode!(Lua.new(), %{a: 1})
      iex> match?({:tref, _}, encoded)
      true

  A value which is already a reference stays that same reference: nothing is
  copied into `lua`. It must therefore come from `lua`, or from a state it came from: one
  made by another state, another fork included, can name a different table
  there. Encode decoded data instead. See
  [References belong to one state](#module-references-belong-to-one-state).
  """
  @spec encode!(t(), term()) :: {term(), t()}
  # Elixir `nil` maps to Lua `nil`, mirroring `decode!/2` so the round trip is
  # lossless. Without this clause `nil` falls into the atom head below and
  # encodes to the string `"nil"`, which is truthy in Lua and silently inverts
  # `if not value then ...` checks (e.g. `return nil, "not found"` patterns).
  def encode!(%__MODULE__{} = lua, nil) do
    {nil, lua}
  end

  def encode!(%__MODULE__{} = lua, special) when is_special(special) do
    {special, lua}
  end

  def encode!(%__MODULE__{} = lua, value) when is_atom(value) and not is_boolean(value) do
    {Atom.to_string(value), lua}
  end

  def encode!(%__MODULE__{state: state} = lua, value) do
    value = Display.unwrap(value)

    if Util.encoded?(value) do
      {value, lua}
    else
      {encoded, state} = encode_value!(value, state, &wrap_callback(&1, &2, lua.measured, :anonymous, []))
      {encoded, %{lua | state: state}}
    end
  end

  defp encode_value!(value, state, fun_wrapper) do
    Value.encode(value, state, fun_wrapper)
  rescue
    _e in [ArgumentError, FunctionClauseError] ->
      reraise Lua.RuntimeException,
              ArgumentError.exception("Failed to encode #{inspect(value)}"),
              __STACKTRACE__
  end

  @doc """
  Encodes a list of values into a list of encoded value

  Useful for encoding lists of return values

      iex> {[1, {:tref, _}, true], _} = Lua.encode_list!(Lua.new(), [1, %{a: 2}, true])
  """
  @spec encode_list!(t(), [term()]) :: {[term()], t()}
  def encode_list!(%__MODULE__{} = lua, list) when is_list(list) do
    Enum.map_reduce(list, lua, &encode!(&2, &1))
  end

  @doc """
  Decodes a Lua value from its internal form

      iex> {encoded, lua} = Lua.encode!(Lua.new(), %{a: 1})
      iex> Lua.decode!(lua, encoded)
      [{"a", 1}]

  A table comes back as a list of `{key, value}` pairs, so this does not undo
  encoding: a struct is not rebuilt, and atom keys come back as strings. To get
  a struct, a list or a map instead, use `decode!/3`. See
  [Getting values back](`m:Lua.Encoder#module-getting-values-back`).

  A shared table is decoded once and its term reused wherever it appears again.
  A reference back to a table still being decoded is left as its `{:tref, id}`.

  A table that lies on a cycle and is reached by more than one path keeps the
  cuts it got on the first path. When a later path reaches it, it decodes to that
  same term, with its `{:tref, id}` where the first path cut, and it is not
  expanded again from the later path's point of view. For
  `local a = {} local b = {a = a} a.b = b return a, b`, the first result is `a`
  with `b` inside it, and the second result is `b` holding only the `{:tref, id}`
  of `a`, not `a` expanded again.
  """
  @spec decode!(t(), term()) :: term()
  def decode!(%__MODULE__{state: state}, value) do
    value |> unwrap_encoded!() |> Value.decode(state)
  rescue
    e in [ArgumentError, KeyError, RuntimeError] ->
      reraise Lua.RuntimeException,
              ArgumentError.exception("Failed to decode #{inspect(value)}" <> decode_reason(e)),
              __STACKTRACE__
  end

  @doc """
  Decodes a Lua value into what `:into` names: a struct, a list of structs, a map
  or a list.

      iex> {[ref], lua} = Lua.eval!(Lua.new(), "return {first = 1, last = 9, step = 1}", decode: false)
      iex> Lua.decode!(lua, ref, into: {Range, only: [:first, :last, :step]})
      1..9//1
      iex> Lua.decode!(lua, ref, into: :map)
      %{"first" => 1, "last" => 9, "step" => 1}

  A script can set only the fields a struct's `Lua.Encoder` derive exposes, or
  those named with `into: {module, only: fields}`; the rest keep their defaults.
  A module can define `from_lua/1` to parse or validate. See `Lua.Decoder` for
  the targets and their rules.

  `:max_decode_nodes` applies as it does to `decode!/2`. Without `:into` this is
  `decode!/2`.

  ## Where values come from

  `Lua.call_function/3` returns a table as a reference, which this reads:

      iex> {[], lua} = Lua.eval!(Lua.new(), "function scores() return {90, 85} end")
      iex> {:ok, [ref], lua} = Lua.call_function(lua, [:scores], [])
      iex> Lua.decode!(lua, ref, into: :list)
      [90, 85]

  `eval!` decodes its results already. Pass `decode: false` to read them here, or
  give the decoded value to `Lua.Decoder.cast!/2`:

      iex> {[ref], lua} = Lua.eval!(Lua.new(), "return {{x = 1}, {x = 2}}", decode: false)
      iex> Lua.decode!(lua, ref, into: [:map])
      [%{"x" => 1}, %{"x" => 2}]
      iex> {[value], _lua} = Lua.eval!(Lua.new(), "return {{x = 1}, {x = 2}}")
      iex> Lua.Decoder.cast!(value, [:map])
      [%{"x" => 1}, %{"x" => 2}]

  Arguments of a `deflua` function arrive as references, so read them in the body:

      iex> defmodule Totals do
      ...>   use Lua.API
      ...>
      ...>   deflua sum(numbers), state do
      ...>     Enum.sum(Lua.decode!(state, numbers, into: :list))
      ...>   end
      ...> end
      iex> lua = Lua.load_api(Lua.new(), Totals)
      iex> {[6], _lua} = Lua.eval!(lua, "return sum({1, 2, 3})")
  """
  @spec decode!(t(), term(), [{:into, Lua.Decoder.target()}]) :: term()
  def decode!(%__MODULE__{} = lua, value, opts) when is_list(opts) do
    case Keyword.validate!(opts, [:into]) do
      [] -> decode!(lua, value)
      [into: target] -> Lua.Decoder.decode!(lua, value, target)
    end
  end

  @doc """
  Decodes a list of encoded values

  Useful for decoding all function arguments in a `deflua`

      iex> {encoded, lua} = Lua.encode_list!(Lua.new(), [1, %{a: 2}, true])
      iex> Lua.decode_list!(lua, encoded)
      [1, [{"a", 2}], true]

  The values share one walk, so `:max_decode_nodes` applies to the whole list.
  """
  @spec decode_list!(t(), [term()]) :: [term()]
  def decode_list!(%__MODULE__{state: state}, list) when is_list(list) do
    list |> Enum.map(&unwrap_encoded!/1) |> Value.decode_list(state)
  rescue
    e in [ArgumentError, KeyError, RuntimeError] ->
      reraise Lua.RuntimeException,
              ArgumentError.exception(
                "Failed to decode #{inspect(undecodable_element(list, state))}" <> decode_reason(e)
              ),
              __STACKTRACE__
  end

  # A freed value's error says what happened and nothing about the heap. The
  # others can carry host data in their message, so they are left out.
  defp decode_reason(%RuntimeError{value: value}), do: ": " <> value
  defp decode_reason(_), do: ""

  # The element that fails when decoded on its own, so the error names it
  # instead of printing the whole list. Falls back to the list if none does.
  defp undecodable_element(list, state), do: Enum.find(list, list, &undecodable?(&1, state))

  defp undecodable?(element, state) do
    element |> unwrap_encoded!() |> Value.decode(state)
    false
  rescue
    _e in [ArgumentError, KeyError, RuntimeError] -> true
    _e in Lua.RuntimeException -> false
  end

  defp unwrap_encoded!(value) do
    value = Display.unwrap(value)

    if not Util.encoded?(value) do
      raise Lua.RuntimeException, ArgumentError.exception("Failed to decode #{inspect(value)}")
    end

    value
  end

  @doc """
  Loads a Lua file into the environment. Any values returned in the global
  scope are thrown away.

  Mimics the functionality of Lua's [dofile](https://www.lua.org/manual/5.3/manual.html#pdf-dofile)

  A file longer than `:max_source_bytes` raises `Lua.CompilerException`, and no
  more than one byte past the limit is read.
  """
  @spec load_file!(t(), String.t()) :: t()
  def load_file!(%__MODULE__{} = lua, path) when is_binary(path) do
    # Add .lua extension if not present
    full_path =
      if String.ends_with?(path, ".lua") do
        path
      else
        path <> ".lua"
      end

    case Limits.read_source(full_path, lua.state.cold.max_source_bytes) do
      {:ok, content} ->
        {_results, lua} = eval!(lua, content)
        lua

      {:too_large, message} ->
        raise Lua.CompilerException, "#{message} in file #{inspect(full_path)}"

      {:error, :enoent} ->
        raise "Cannot load lua file, #{inspect(full_path)} does not exist"

      {:error, reason} ->
        raise "Cannot load lua file #{inspect(full_path)}: #{reason}"
    end
  end

  @doc """
  Inject functions written with the `deflua` macro into the Lua runtime.

  See `Lua.API` for more information on writing api modules

  ### Options
  * `:scope` - (optional) scope, overriding whatever is provided in `use Lua.API, scope: ...`
  * `:data` - (optional) - data to be passed to the Lua.API.install/3 callback

  """
  @spec load_api(t(), module(), keyword()) :: t()
  def load_api(lua, module, opts \\ []) do
    opts = Keyword.validate!(opts, [:scope, :data])
    funcs = :functions |> module.__info__() |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    scope = opts[:scope] || module.scope()
    # What errors name: the path the script calls, not the module's own scope.
    path = List.wrap(scope)

    lua = ensure_scope!(lua, scope)

    lua =
      Enum.reduce(module.__lua_functions__(), lua, fn {name, with_state?, variadic?}, lua ->
        arities = Map.get(funcs, name)

        func =
          if variadic? do
            wrap_variadic_function(module, path, name, with_state?)
          else
            wrap_function(module, path, name, arities, with_state?)
          end

        set!(lua, List.wrap(scope) ++ [to_string(name)], func)
      end)

    lua = record_api(lua, module, Enum.map(path, &to_string/1))

    Lua.API.install(lua, module, scope, opts[:data])
  end

  @doc """
  The documentation of what a script running on `lua` can call, sorted by name:
  the Elixir functions loaded with `load_api/3`, and every function and constant
  of the standard library. See `Lua.Doc`.

  `source` is `:host` for the former and `:stdlib` for the latter, so your own
  functions are one `Enum.filter/2` away. A Lua function a script puts under a
  standard library name is `:script`, not one of yours:

      iex> lua = Lua.load_api(Lua.new(), Lua.API.Help)
      iex> own = Enum.filter(Lua.docs(lua), &(&1.source == :host))
      iex> Enum.flat_map(own, fn doc -> Enum.map(doc.signatures, & &1.signature) end)
      ["help.get(name)", "help.search([query])"]
      iex> lua = Lua.sandbox(lua, [:help, :get])
      iex> Enum.map(Enum.filter(Lua.docs(lua), &(&1.source == :host)), & &1.status)
      [:sandboxed, :available]

  `status` and `compatibility` say what this state does with a standard library
  function, and how it differs from PUC Lua 5.3:

      iex> docs = Map.new(Lua.docs(Lua.new()), &{&1.name, &1})
      iex> {docs["string.len"].status, docs["os.getenv"].status, docs["lfs.dir"].status}
      {:available, :sandboxed, :unavailable}

  A host function is listed while a script can still call it: one which
  `set!/3`, a script or a later load has replaced or removed is left out. A
  standard library name stays: as `:removed`, or, when something else was put
  under it, with the `source` `Lua.Doc` describes. Other functions set with `set!/3`, also those an
  `c:Lua.API.install/3` callback sets, are not listed.
  """
  @spec docs(t()) :: [Lua.Doc.t()]
  def docs(%__MODULE__{state: state}), do: Lua.Doc.of_state(state)

  @doc """
  Gives Lua code running on `lua` a time limit, in milliseconds from now.

  `timeout` is a non-negative integer, or `:infinity` to remove the limit (the
  default). Any other value raises `ArgumentError`.

      iex> lua = Lua.new() |> Lua.set_deadline(:timer.minutes(1))
      iex> {[45], _lua} = Lua.eval!(lua, "local s = 0 for i = 1, 9 do s = s + i end return s")

  When the time is up, running Lua raises a catchable `"deadline exceeded"`
  error. A `0` timeout is already up:

      iex> script = "return function() while true do end end"
      iex> {[spin], lua} = Lua.eval!(Lua.new(), script, decode: false)
      iex> {:error, error, _lua} = lua |> Lua.set_deadline(0) |> Lua.call_function(spin, [])
      iex> Exception.message(error) =~ "deadline exceeded"
      true

  The limit is soft. Lua checks the clock at loop iterations, at calls between
  Lua functions, and before every call to an Elixir or standard library
  function, so a single long step can pass the time by seconds. No such function starts once
  the time is up. Nothing interrupts work between two checks: an Elixir function
  that is already running, or a long `string.rep`, pattern match or table
  operation. Only killing the process from outside is a hard limit.

  Once the time is up, it stays up on the state returned from the run. Every
  later evaluation on that state raises again at its first check, until you call
  `set_deadline/2` again. A `pcall` that was running when the time ran out
  catches the error, but any loop or call after it raises again, `pcall`
  included.
  """
  @spec set_deadline(t(), timeout()) :: t()
  def set_deadline(%__MODULE__{state: state} = lua, :infinity), do: %{lua | state: %{state | deadline: :infinity}}

  # A zero timeout is up already, so it takes the same form as a deadline Lua found passed:
  # every later loop or call raises, not only one that lands on a clock read.
  def set_deadline(%__MODULE__{state: state} = lua, 0), do: %{lua | state: %{state | deadline: :passed}}

  def set_deadline(%__MODULE__{state: state} = lua, timeout) when is_integer(timeout) and timeout > 0 do
    %{lua | state: %{state | deadline: System.monotonic_time(:millisecond) + timeout}}
  end

  def set_deadline(%__MODULE__{}, timeout) do
    raise ArgumentError,
          "expected a non-negative integer number of milliseconds or :infinity, got: #{inspect(timeout)}"
  end

  @doc """
  Returns the milliseconds left before the deadline, or `:infinity` if none is set.

  It returns `0` once the time is up and never a negative number.

      iex> Lua.new() |> Lua.deadline()
      :infinity

      iex> Lua.new() |> Lua.set_deadline(60_000) |> Lua.deadline() > 0
      true

  To give a nested call a shorter limit and then put the old one back, read
  the time left first and set it again afterwards. The time the nested call
  used is not taken off it, so subtract that yourself if it matters.
  """
  @spec deadline(t()) :: non_neg_integer() | :infinity
  def deadline(%__MODULE__{state: %{deadline: :infinity}}), do: :infinity
  def deadline(%__MODULE__{state: %{deadline: :passed}}), do: 0
  def deadline(%__MODULE__{state: %{deadline: at}}), do: max(at - System.monotonic_time(:millisecond), 0)

  @doc """
  Puts a private value in storage for use in Elixir functions

      iex> Lua.new() |> Lua.put_private(:api_key, "1234")
  """
  @spec put_private(t(), term(), term()) :: t()
  def put_private(%__MODULE__{state: state} = lua, key, value) do
    %{lua | state: State.put_private(state, key, value)}
  end

  @doc """
  Gets a private value in storage for use in Elixir functions

      iex> lua = Lua.new() |> Lua.put_private(:api_key, "1234")
      iex> Lua.get_private(lua, :api_key)
      {:ok, "1234"}
  """
  @spec get_private(t(), term()) :: {:ok, term()} | :error
  def get_private(%__MODULE__{state: state}, key) do
    {:ok, State.get_private(state, key)}
  rescue
    KeyError -> :error
  end

  @doc """
  Gets a private value in storage for use in Elixir functions, raises if the key doesn't exist

      iex> lua = Lua.new() |> Lua.put_private(:api_key, "1234")
      iex> Lua.get_private!(lua, :api_key)
      "1234"
  """
  @spec get_private!(t(), term()) :: term()
  def get_private!(%__MODULE__{} = lua, key) do
    case get_private(lua, key) do
      {:ok, value} -> value
      :error -> raise "private key `#{inspect(key)}` does not exist"
    end
  end

  @doc """
  Deletes a key from private storage

      iex> lua = Lua.new() |> Lua.put_private(:api_key, "1234")
      iex> lua = Lua.delete_private(lua, :api_key)
      iex> Lua.get_private(lua, :api_key)
      :error
  """
  @spec delete_private(t(), term()) :: t()
  def delete_private(%__MODULE__{state: state} = lua, key) do
    %{lua | state: State.delete_private(state, key)}
  end

  @doc """
  Frees tables, closure cells and userdata that Lua can no longer reach.

  A long-lived state that keeps running code grows without bound unless it
  is collected. `Lua.new(gc: :auto)` collects for you, between and during
  evaluations; this is the manual lever, for a state left at `:manual` or for choosing
  when a collection happens.

  ## What it costs

  Called in the default `:auto` mode, it does nothing until enough new objects
  have been allocated. When it does collect, the cost is not only that of the
  new objects: every live closure variable is scanned, and so is the whole of
  each older table written since the previous collection. With a large live
  heap that can make a short call many times slower. In one measurement, with
  300,000 live closures and a call making 1,000 temporary tables, a call went
  from 0.15 ms to 20 ms under `gc: :auto`. To collect less often, raise
  `:gc_minor_after` and `:gc_major_pause` (see `new/1`).

  A collection also needs memory for a second copy of its bookkeeping, so a
  `:max_heap_size` limit on the process has to leave room for it. In the same
  measurements a state of about 35 MB needed a limit of about 232 MB with
  collection and 150 MB without.

  ## What you can rely on

  These rules cover references to tables, functions and userdata that your
  Elixir code holds, for example from `decode: false` or `encode!/2`. A
  *call* is anything that runs Lua, such as `eval!/3` or `call_function/3`.

    1. A reference you hold when a call begins is valid until that call
       returns, including inside the callbacks it runs. What a call returns
       is valid when you get it.
    2. Inside a callback, everything the callback holds stays valid until it
       returns: its arguments, what it read or made, and what the calls it
       made returned or raised. An automatic collection never frees any of
       these. Only this function, called inside the callback, can: it frees
       what was made during this callback that Lua can no longer reach and
       that is not in `:keep`, and keeps everything older than the callback.
       Once the callback has returned, rule 3 applies to what it made, even
       while the script that called it is still running.
    3. After a call returns, a reference stays valid only if Lua can still reach it (from a
       global, say, or from what one of your callbacks captured), or it is in
       private storage, or you passed it to this function in `:keep`.
       Anything else may be freed. `:keep` covers only the collection it is
       passed to, so pass it again each time. An automatic collection takes
       no `:keep`: with `gc: :auto`, store what you want to keep. This
       function is not a call in the sense above, and may free at once
       whatever this rule does not protect.
    4. A collection never reuses an id, so a reference to something freed does
       not come to mean another value. Reading or writing a freed table,
       reading freed userdata and reading a freed function's captured
       variables raise an error that says so. Not every use is checked,
       though: a freed reference can be passed along, stored or asked its
       type, and a function can assign to a freed captured variable. Calling a
       freed `string.gmatch` iterator raises under `gc: :auto`, and on a
       `:manual` state just reports no more matches. Do not count on an error
       to find a lost reference.
    5. Older copies of a state keep working: a collection leaves the state it
       was given as it was. A reference, though, means something only with the
       state it came from, or one derived from that state. Never use it with
       any other, an older state or another fork included: there it can
       silently name another value, which a script can then read and change.
    6. A callback must return the state it was given, or one derived from it.
       Returning one kept from an earlier callback or call is not supported
       and is not checked: it may raise, or silently give the script a
       different table.

  Write your code to these rules. A given collection may free less than they
  allow, for instance an automatic one also spares the arguments of the call
  that triggered it, but that is not something to depend on.

  A `%Lua{}` that a callback captured is not looked into: a reference read out
  of it is not protected, like any other held only in Elixir.

  ## Weak tables

  A table whose metatable has a `__mode` string holding `k`, `v` or both is
  weak, as in Lua 5.3: a full collection removes the entries whose weak key or
  weak value is a table, a userdata or a Lua function that nothing else
  reaches. Strings, numbers, booleans and functions written in Elixir are never
  removed. A table with weak keys and strong values is an ephemeron table, so a
  value that refers to its own key does not keep the entry.

    * Only full collections remove entries: `mode: :major`, `:auto` when a full
      one is due, and `collectgarbage()` under `gc: :auto`. A minor collection
      leaves weak tables as they are.
    * A state that never collects ignores `__mode`.
    * A full collection made while a script runs keeps everything older than
      the loop that is running, so it removes only entries for newer objects
      (and a function only if it captured a local that new). Older entries go
      at a full collection between calls.
    * A reference you hold only in Elixir does not keep an entry, as it does
      not keep anything else: pass it to `:keep`.
    * A local a script no longer reads may keep its object a while longer, or
      let go of it sooner, than PUC-Lua would.

  A `__gc` metamethod is never called, even when its table is freed.

  ## From a script

  Under `gc: :auto`, `collectgarbage()` (or `"collect"`) collects as soon as it
  returns, and `"step"` does the next collection that would be due, answering
  `true`. Both reach only what the running loop may free (see `new/1`), and
  cost the script one instruction of `:max_instructions` for every object on
  the heap. `"count"` estimates kilobytes from the number of objects, counting
  neither their contents nor strings. `"stop"`, `"restart"`, `"setpause"` and
  `"setstepmul"` are accepted and do nothing: the collector protects the host's
  memory, so a script cannot switch it off.

  Without `gc: :auto` a script cannot collect: `collectgarbage()` does nothing
  and `"count"` returns `0.0, 0`.

  ## Where it may be called

  Between evaluations, or inside an Elixir callback, with the `%Lua{}` the
  callback was given or one derived from it. A `%Lua{}` that leaves a callback
  by `throw`, or by any route other than the callback returning, still counts
  as running and can never be collected in full; go on with the state you had
  before the call.

  A collection runs in the calling process and nothing bounds how long it
  takes. A major one grows with the live heap, and `:max_instructions` does
  not count it. Elixir data in private storage, or captured by callbacks, is
  walked by every collection.

  ## Options

    * `:keep` - (default `[]`) extra values to treat as roots.
    * `:mode` - (default `:auto`) one of:
      * `:auto` - does nothing until `:gc_minor_after` tables, closure cells
        and userdata have been allocated since the last collection, then
        runs a minor collection, followed by a major one once the heap
        reaches `:gc_major_pause` percent of what survived the last one
        (see `new/1`). The first `:auto` collection on a `gc: :manual` state
        is always major.
      * `:minor` - frees only unreachable objects created since the last
        collection. Older garbage waits for a major collection.
      * `:major` - traces and frees the whole heap.

  ```elixir
  iex> lua = Lua.new()
  iex> {_, lua} = Lua.eval!(lua, "for i = 1, 100 do local t = {i} end")
  iex> lua = Lua.gc(lua, mode: :major)
  iex> {[42], _} = Lua.eval!(lua, "return 42")
  ```

  ## Telemetry

  Every collection pass, automatic or manual, is a `:telemetry` span. An
  `:auto` call that runs a minor and then a major collection is two spans,
  and one that finds nothing to do emits nothing.

  | Event | Measurements |
  | ----- | ------------ |
  | `[:lua, :gc, :start]` | `:system_time`, `:monotonic_time`, `:heap_size`, `:young` |
  | `[:lua, :gc, :stop]` | `:duration`, `:monotonic_time`, `:heap_before`, `:heap_after`, `:freed`, `:freed_tables`, `:freed_upvalues`, `:freed_userdata`, `:young_before`, `:remembered`, `:next_major_at` |
  | `[:lua, :gc, :exception]` | `:duration`, `:monotonic_time` |

  Times are in `:native` units. The sizes are numbers of objects (tables,
  closure cells and userdata), not bytes. `:young` and `:young_before` count
  those allocated since the last collection, and `:remembered` the older
  tables written since then.

  All three events carry `:mode` (`:minor` or `:major`, what the pass is),
  `:requested_mode` (`:auto`, `:minor` or `:major`), `:trigger` (`:automatic`,
  or `:explicit` for this function and a script's `collectgarbage()`) and `:telemetry_span_context`. `:exception` adds `:kind`,
  `:reason` and `:stacktrace`; so that no heap contents reach a handler,
  `:reason` is only the exception's module and the stacktrace holds arities in
  place of arguments. A collection raising is a bug in this library.

  Counting collections:

      defmodule GCCounter do
        def attach(counter) do
          :telemetry.attach("lua-gc-counter", [:lua, :gc, :stop], &__MODULE__.handle/4, counter)
        end

        def handle(_event, %{freed: freed}, %{mode: mode}, counter) do
          slot = if mode == :minor, do: 1, else: 2
          :counters.add(counter, slot, 1)
          :counters.add(counter, 3, freed)
        end
      end

      counter = :counters.new(3, [])
      GCCounter.attach(counter)

      lua = Lua.new(gc: :auto)
      {_, _lua} = Lua.eval!(lua, "for i = 1, 5000 do local t = {i} end")

      [minor: :counters.get(counter, 1), major: :counters.get(counter, 2), freed: :counters.get(counter, 3)]

  A handler runs in the process that is collecting, so keep it short.
  """
  @spec gc(t(), keyword()) :: t()
  def gc(%__MODULE__{state: state} = lua, opts \\ []) do
    opts = Keyword.validate!(opts, keep: [], mode: :auto)
    mode = Keyword.fetch!(opts, :mode)
    keep = Keyword.fetch!(opts, :keep)

    if not is_list(keep) do
      raise ArgumentError, ":keep must be a list, got: #{inspect(keep)}"
    end

    if mode not in [:auto, :minor, :major] do
      raise ArgumentError, ":mode must be :auto, :minor or :major, got: #{inspect(mode)}"
    end

    case lua do
      %{state: %State{running: true}, floor: floor} when is_integer(floor) ->
        %{lua | state: GC.collect_in_callback(state, floor, keep, mode)}

      _ ->
        %{lua | state: state |> GC.collect(keep, mode) |> Files.sweep()}
    end
  end

  @doc """
  The file system of a state made with `Lua.Sandbox.files/3`, with everything
  scripts have written to it.

      iex> lua = Lua.new(sandbox: Lua.Sandbox.files(%{}))
      iex> {_, lua} = Lua.eval!(lua, ~S[io.open("/out/report.txt", "w"):write("done"):close()])
      iex> {:ok, names, fs} = VFS.readdir(Lua.files(lua), "/out")
      iex> Enum.to_list(names)
      ["report.txt"]
      iex> {:ok, report, _fs} = VFS.read_file(fs, "/out/report.txt")
      iex> report
      "done"

  It is the file system you gave, updated, and a map given comes back as a
  [`VFS`](https://hexdocs.pm/vfs). Read and write it with `VFS.read_file/2`,
  `VFS.write_file/3` and the rest, or give it to the next state. To see what a
  script did, list the directories and read the files you care about. Raises
  `ArgumentError` when the state has no file system, and `Lua.RuntimeException`
  when something a script wrote cannot be saved.
  """
  @spec files(t()) :: VFS.Mountable.t()
  def files(%__MODULE__{state: state}) do
    has_files!(state)

    case Files.save(state) do
      {:ok, saved} -> saved.cold.files.fs
      {:error, message, _state} -> raise lost(message)
    end
  end

  @doc """
  What went wrong inside the file system of a state in the last evaluation, or
  `nil`.

  A file system of your own that raises, throws, exits or returns something
  that is not an answer gives the script an input or output error, which it may
  handle and carry on. The original is kept here, as a
  `Lua.FileError`, for the host to log or raise. It is forgotten when
  the next `eval/3`, `eval!/3`, `call_function/3` or `call_function!/3` starts,
  so look at it on the state that call returned. One made by a host function
  while a script runs forgets nothing. Raises `ArgumentError` when the state
  has no file system.
  """
  @spec file_error(t()) :: Lua.FileError.t() | nil
  def file_error(%__MODULE__{state: state}) do
    has_files!(state)

    state.cold.files.failure
  end

  @doc """
  Gives a state another file system, or the files of a map of paths to contents.

      iex> lua = Lua.new(sandbox: Lua.Sandbox.files(VFS.Memory.new()))
      iex> {:ok, fs} = VFS.write_file(Lua.files(lua), "/in.txt", "42")
      iex> lua = Lua.put_files(lua, fs)
      iex> {[answer], _lua} = Lua.eval!(lua, ~S[return io.open("/in.txt"):read("n")])
      iex> answer
      42

  Files a script had open are closed, what was not saved in them is dropped, and
  the limits on what scripts write count from zero again.
  """
  @spec put_files(t(), VFS.Mountable.t() | %{optional(String.t()) => binary()}) :: t()
  def put_files(%__MODULE__{state: state} = lua, fs) do
    has_files!(state)

    %{lua | state: Files.replace(state, Lua.Files.Backend.from_host!(fs))}
  end

  defp has_files!(%State{cold: %{files: nil}}) do
    raise ArgumentError, "this state has no file system. Make it with Lua.new(sandbox: Lua.Sandbox.files(fs))"
  end

  defp has_files!(_state), do: :ok

  # Note: These functions are called from load_api and always go through set!/3's
  # arity-2 clause, which wraps the state as %Lua{} before calling. So `lua` is
  # already a %Lua{} struct — do NOT call wrap() again.
  defp wrap_variadic_function(module, scope, function_name, with_state?) do
    if with_state? do
      fn args, lua ->
        execute_function(module, scope, function_name, [args, lua], lua)
      end
    else
      fn args, lua ->
        execute_function(module, scope, function_name, [args], lua)
      end
    end
  end

  # credo:disable-for-lines:25
  defp wrap_function(module, scope, function_name, arities, with_state?) do
    if with_state? do
      fn args, lua ->
        if (length(args) + 1) in arities do
          execute_function(module, scope, function_name, args ++ [lua], lua)
        else
          arities = Enum.map(arities, &(&1 - 1))

          raise Lua.RuntimeException,
            function: function_name,
            scope: scope,
            message: "expected #{Enum.join(arities, " or ")} arguments, got #{length(args)}"
        end
      end
    else
      fn args, lua ->
        if length(args) in arities do
          execute_function(module, scope, function_name, args, lua)
        else
          raise Lua.RuntimeException,
            function: function_name,
            scope: scope,
            message: "expected #{Enum.join(arities, " or ")} arguments, got #{length(args)}"
        end
      end
    end
  end

  # Tags of the two-element tuples that are already encoded values, so a list
  # starting with one is a list of return values and not a list of pairs.
  @encoded_pair_tags [:tref, :udref, :native_func, :userdata]

  defp execute_function(module, scope, function_name, args, lua) do
    case apply(module, function_name, args) do
      # Table-like keyword list
      [{tag, _} | _rest] when tag not in @encoded_pair_tags ->
        raise_unencoded_table!("keyword lists", function_name, scope)

      %Lua{} ->
        raise Lua.RuntimeException,
              ArgumentError.exception(
                "#{callback_label(scope, function_name)} failed, " <>
                  "it returned the Lua state alone, return {values, lua}"
              )

      {:error, reason} ->
        # No state came back with the reason, so a reference in it is read
        # against the one the function was handed, and trusted like a returned
        # value. One that names nothing there is refused here, before a table
        # made later can take its id.
        raise_reason!(ProtectedCall.resolvable(reason, lua.state), lua, lua.state, function_name, scope)

      {:error, reason, %Lua{} = returned_lua} ->
        raise_reason!(reason, returned_lua, returned_lua.state, function_name, scope)

      # `wrap_callback/5` encodes what is returned here. `{:userdata, term}` is
      # one value, even when the term is a `%Lua{}`.
      {data, %Lua{} = returned_lua} when data != :userdata ->
        {data, returned_lua}

      data ->
        {data, lua}
    end
  rescue
    e in [Lua.RuntimeException] ->
      reraise relabel(e, __STACKTRACE__, module, function_name, scope), __STACKTRACE__
  catch
    thrown_value ->
      {:error, "Value thrown during function '#{function_name}' execution: #{inspect(thrown_value)}"}
  end

  # `runtime_exception!/1` only knows the module's own scope. An error raised in
  # this module under this function's name is this call's own, and gets the
  # loaded one. Any other keeps what it says: a nested call has named it already.
  defp relabel(%Lua.RuntimeException{original: original} = exception, [{module, _, _, _} | _], module, name, scope)
       when is_list(original) do
    if original[:function] == name and original[:scope] == module.scope(),
      do: %{exception | original: Keyword.put(original, :scope, scope)},
      else: exception
  end

  defp relabel(exception, _stacktrace, _module, _name, _scope), do: exception

  defp record_api(%{state: %{cold: cold} = state} = lua, module, scope) do
    apis = Lua.Doc.record(cold.apis, state, module, scope)

    %{lua | state: %{state | cold: %{cold | apis: apis}}}
  end

  defp ensure_scope!(lua, []) do
    lua
  end

  defp ensure_scope!(lua, scope) do
    set!(lua, scope, %{})
  end

  defp wrap(%{gc: %{auto?: auto?}} = state), do: %__MODULE__{state: state, gc_auto?: auto?}

  # Builds the `{:native_func, closure}` for a user-supplied Elixir callback.
  #
  # Both arities speak the documented `t:Lua.t/0` convention at the VM
  # boundary: the raw `Lua.VM.State` handed in by the executor is wrapped as a
  # `%Lua{}` for the callback, the returned `%Lua{}` is unwrapped back to its
  # raw `.state`, and returns which are not Lua values are encoded. Sharing one builder
  # keeps `Lua.set!/3` at a path, functions nested inside a `set!` value, and
  # `Lua.encode!/2` on the same convention. `function_name`/`scope` feed only
  # the error message.
  #
  # Lua compares the result and uses it as a table key, so wrapping the same
  # function again must give an equal value. The closure captures two things
  # that depend only on `func`: `mark`, for the collector and `tostring` (see
  # `Lua.VM.GC.function_mark/1`), and `size`, which `Lua.VM.FunctionSize` reads
  # back when another function captures this one. The guard always passes: it is
  # there so that the closure keeps them.
  #
  # Returns the state too: measuring is charged to its instruction budget.
  defp wrap_callback(func, state, hint, function_name, scope, named? \\ false)

  defp wrap_callback(func, state, hint, function_name, scope, named?) when is_function(func, 1) do
    mark = GC.function_mark(func)
    {size, state} = measure_callback!(func, state, hint, function_name, scope)

    wrapped =
      {:native_func,
       fn args, state when args !== mark and args !== size ->
         try do
           return = List.wrap(func.(args))

           if Util.list_encoded?(return),
             do: {return, state},
             else: encode_returns(return, state, FunctionSize.hint(func, size), function_name, scope)
         rescue
           # This function was handed no state, so no reference it raises can
           # be shown to be this one's.
           e ->
             e = name_host_function(e, scope, function_name, named?)
             reraise ProtectedCall.disown(e), __STACKTRACE__
         catch
           kind, reason -> Files.carry(kind, reason, __STACKTRACE__, state)
         end
       end}

    {wrapped, state}
  end

  defp wrap_callback(func, state, hint, function_name, scope, named?) when is_function(func, 2) do
    mark = GC.function_mark(func)
    {size, state} = measure_callback!(func, state, hint, function_name, scope)

    wrapped =
      {:native_func,
       fn args, state when args !== mark and args !== size ->
         # Marks the state this call hands out, and so every state made from it,
         # for `ProtectedCall.leave_callback/3`.
         callback_mark = make_ref()

         lua = %{
           wrap(%{state | cold: %{state.cold | callback_mark: callback_mark}})
           | measured: FunctionSize.hint(func, size),
             floor: state.next_id
         }

         try do
           case func.(args, lua) do
             {:error, reason, %__MODULE__{} = returned_lua} ->
               raise_reason!(reason, returned_lua, returned_lua.state, function_name, scope)

             {value, %__MODULE__{} = lua} when value != :userdata ->
               value = List.wrap(value)

               # Built directly on the common path: an extra tuple here shows in
               # a loop of calls.
               if Util.list_encoded?(value) do
                 {value, %{lua.state | cold: %{lua.state.cold | callback_mark: state.cold.callback_mark}}}
               else
                 {value, returned} = encode_returns(value, lua.state, lua.measured, function_name, scope)
                 {value, %{returned | cold: %{returned.cold | callback_mark: state.cold.callback_mark}}}
               end

             value ->
               value = List.wrap(value)

               if Util.list_encoded?(value),
                 do: {value, state},
                 else: encode_returns(value, state, FunctionSize.hint(func, size), function_name, scope)
           end
         rescue
           e ->
             e = name_host_function(e, scope, function_name, named?)
             e = ProtectedCall.leave_callback(e, callback_mark, state)
             # Reading the stack trace costs on every raise, and only a state
             # with files has anything to take from it.
             if is_nil(state.cold.files) do
               reraise e, __STACKTRACE__
             else
               {e, stacktrace} = ProtectedCall.adopt_carried(e, __STACKTRACE__, callback_mark, state)
               reraise e, stacktrace
             end
         catch
           kind, reason ->
             stacktrace = Files.hand_out(__STACKTRACE__, state, callback_mark)
             Files.carry(kind, reason, stacktrace, state)
         end
       end}

    {wrapped, state}
  end

  # While Lua is running the script decides how often this happens, so the walk
  # is charged and stops with the budget, and a function too large to measure is
  # refused. While nothing runs it is the host's own to make, unless it shares too
  # much: a callback may be wrapping into another `%Lua{}` for a script. A walk
  # that gives up cannot tell how much it shares, and is let through.
  defp measure_callback!(
         _func,
         %State{cold: %{max_shared_function_words: :infinity, max_function_terms: :infinity}} = state,
         _hint,
         _function_name,
         _scope
       ) do
    {FunctionSize.unmeasured(), state}
  end

  defp measure_callback!(func, %State{running: running} = state, hint, function_name, scope) do
    {result, walked} = FunctionSize.measure(func, state.cold.max_function_terms, hint, max_walk(state))
    state = if running, do: Limits.charge!(state, walked), else: state

    cond do
      result != :too_large and FunctionSize.excess(result) <= state.cold.max_shared_function_words ->
        {result, state}

      result == :too_large and not running ->
        {FunctionSize.unmeasured(), state}

      result == :too_large ->
        refuse_callback!(state, function_name, scope, too_large_message(state))

      true ->
        refuse_callback!(state, function_name, scope, too_shared_message(state))
    end
  end

  # The terms the rest of the budget pays for: walking more raises in `charge!/2`.
  defp max_walk(%State{running: true, max_instructions: max, instruction_count: count}) when is_integer(max),
    do: max(max - count, 0) * Limits.work_per_instruction()

  defp max_walk(_state), do: :infinity

  defp too_shared_message(%State{cold: %{max_shared_function_words: limit}}) do
    "the function captures other functions too many times over: " <>
      "what it captures more than once would pass :max_shared_function_words (#{limit})"
  end

  defp too_large_message(%State{cold: %{max_function_terms: limit}}) do
    "the function captures more than :max_function_terms (#{limit}) terms"
  end

  # The count of instructions goes with the exception, so that a script which
  # catches the refusal has still paid for the measurement.
  defp refuse_callback!(state, function_name, scope, message) do
    exception =
      Lua.RuntimeException.exception(
        ArgumentError.exception("#{callback_label(scope, function_name)} failed, #{message}")
      )

    raise Map.put(exception, :__lua_tally__, state.instruction_count)
  end

  # Encodes a callback's return values which are not all Lua values already, the
  # way `encode!/2` does. A function among them is measured here, once.
  defp encode_returns(values, state, hint, function_name, scope) do
    encode_measured(values, state, &wrap_callback(&1, &2, hint, function_name, scope))
  rescue
    _e in [ArgumentError, FunctionClauseError] ->
      reraise_unencodable!(unencodable_reason(values), function_name, scope, __STACKTRACE__)

    e in [Lua.RuntimeException] ->
      # A function refused by `measure_callback!/5` is labeled already, and
      # carries the instructions it cost.
      if ProtectedCall.tallied?(e), do: reraise(e, __STACKTRACE__)
      reraise_unencodable!(encode_reason(e), function_name, scope, __STACKTRACE__)
  end

  # Measuring a function is charged to the state, which an encoding error would
  # lose with it, and `pcall` would then refund the work. So encode once without
  # measuring, marking the state if there is a function. If there is one,
  # everything else has now encoded, and a second pass measures it.
  defp encode_measured(values, state, fun_wrapper) do
    marker = fn _fun, state -> {nil, %{state | cold: %{state.cold | callback_mark: :function_returned}}} end

    case encode_values(values, state, marker) do
      {_values, %{cold: %{callback_mark: :function_returned}}} -> encode_values(values, state, fun_wrapper)
      encoded -> encoded
    end
  end

  defp encode_values(values, state, fun_wrapper) do
    Enum.map_reduce(values, state, fn value, state ->
      unwrapped = Display.unwrap(value)

      if Util.encoded?(unwrapped),
        do: {unwrapped, state},
        else: Value.encode(unwrapped, state, fun_wrapper)
    end)
  end

  # Raised as a host exception: the message quotes host data.
  defp reraise_unencodable!(reason, function_name, scope, stacktrace) do
    reraise Lua.RuntimeException,
            ArgumentError.exception("#{callback_label(scope, function_name)} failed, #{reason}"),
            stacktrace
  end

  # A table-shaped value is the one most likely to carry host data into a log,
  # so the message only quotes values which are not.
  defp unencodable_reason(values) do
    if Enum.any?(values, &(is_map(&1) or is_list(&1))),
      do: "deflua functions must return encoded data, got a table holding a value that cannot be encoded",
      else: "deflua functions must return encoded data, got #{inspect(values)}"
  end

  defp encode_reason(%Lua.RuntimeException{original: reason}) when is_binary(reason), do: reason

  defp encode_reason(%Lua.RuntimeException{original: original}) when is_exception(original),
    do: Exception.message(original)

  defp encode_reason(%Lua.RuntimeException{} = exception), do: Exception.message(exception)

  # The reason of `{:error, reason}` is the error value. The script gets it
  # encoded, and `:value` of the exception has that too, while the reason as it
  # was returned stays on the wrapped error. A reason which cannot be encoded
  # reaches the script as the message used for any host failure.
  defp raise_reason!(reason, %__MODULE__{} = lua, kept, function_name, scope) do
    if Util.encoded?(reason) do
      raise RuntimeError, value: reason, state: kept
    else
      {seen, state} = encode_error_value(reason, lua, function_name, scope)
      # Tagged, because an encoder may turn the reason into nil.
      raise RuntimeError, value: reason, lua_value: {:encoded_reason, seen}, state: state
    end
  end

  defp encode_error_value(reason, %__MODULE__{state: state, measured: hint}, function_name, scope) do
    {[seen], state} = encode_returns([reason], state, hint, function_name, scope)
    {seen, state}
  rescue
    e in [Lua.RuntimeException] ->
      if ProtectedCall.tallied?(e), do: reraise(e, __STACKTRACE__)
      {ProtectedCall.host_error_message(), state}
  end

  # Arguments from the host are encoded like returned values. Those of a call
  # made from inside a callback are usually Lua values already.
  defp encode_and_call(function, args, %__MODULE__{state: state, measured: hint}) do
    if Util.list_encoded?(args) do
      function |> charge_and_call(args, state) |> place_error(function)
    else
      case encode_arguments(args, state, hint) do
        {:ok, args, state} -> function |> charge_and_call(args, state) |> place_error(function)
        {:error, exception} -> {:error, exception, state}
      end
    end
  end

  # A function of a program put together from templates knows where its lines
  # were written, which the error it raised does not.
  defp place_error({:error, exception, state} = result, {_kind, proto, _upvalues}) do
    case Lua.Fragment.origin_at(proto, exception) do
      nil -> result
      origin -> {:error, Map.put(exception, :__lua_origin__, origin), state}
    end
  end

  defp place_error(result, _function), do: result

  defp encode_arguments(args, state, hint) do
    {args, state} = encode_measured(args, state, &wrap_callback(&1, &2, hint, :anonymous, []))
    {:ok, args, state}
  rescue
    e in [Lua.RuntimeException] ->
      {:error, e}

    _e in [ArgumentError, FunctionClauseError] ->
      # The arguments are host data, so the message leaves them out.
      message = "cannot encode the arguments into Lua values" <> unencodable(args)
      {:error, Lua.RuntimeException.exception(ArgumentError.exception(message))}

    # Anything else an encoder raises, for the caller to wrap like a failure of
    # the function.
    e ->
      {:error, e}
  end

  # Which argument has no Lua form, and what kind of thing it is.
  defp unencodable(args) do
    args
    |> Enum.with_index(1)
    |> Enum.find_value("", fn {arg, i} ->
      case no_lua_form(arg) do
        nil -> nil
        kind -> ": argument #{i} of :args #{if kind == arg_kind(arg), do: "is", else: "holds"} #{kind}" <> named_hint(arg)
      end
    end)
  end

  defp no_lua_form(value) do
    cond do
      Util.encoded?(value) or is_atom(value) or is_function(value) -> nil
      is_struct(value) -> nil
      is_map(value) -> Enum.find_value(value, fn {k, v} -> no_lua_form(k) || no_lua_form(v) end)
      is_list(value) and not List.improper?(value) -> Enum.find_value(value, &list_item/1)
      true -> arg_kind(value)
    end
  end

  defp list_item({key, value}) when is_atom(key) or is_binary(key), do: no_lua_form(value)
  defp list_item(value), do: no_lua_form(value)

  defp arg_kind(value) when is_pid(value), do: "a pid, which has no Lua form"
  defp arg_kind(value) when is_port(value), do: "a port, which has no Lua form"
  defp arg_kind(value) when is_reference(value), do: "a reference, which has no Lua form"
  defp arg_kind(value) when is_tuple(value), do: "a tuple, which has no Lua form"
  defp arg_kind(value) when is_list(value), do: "an improper list, which has no Lua form"
  defp arg_kind(_), do: "a value with no Lua form"

  # `args: [total: 5]` is a list of one tuple, where a table was meant.
  defp named_hint({key, _}) when is_atom(key), do: ". For a table with names, put a map in the list: args: [%{...}]"
  defp named_hint(_), do: ""

  # A host exception like the one above, so `pcall` does not see the advice. The
  # message leaves the returned value out: a table-shaped value is the one most
  # likely to carry host data into a log.
  defp raise_unencoded_table!(shape, function_name, scope) do
    raise Lua.RuntimeException,
          ArgumentError.exception(
            "#{callback_label(scope, function_name)} failed, " <>
              "#{shape} must be explicitly encoded to tables using Lua.encode!/2"
          )
  end

  defp callback_label([], function_name), do: "#{function_name}()"
  defp callback_label(scope, function_name), do: "#{Enum.join(scope, ".")}.#{function_name}()"

  # The first element of a path is always a global's name. Below it, :inf,
  # :neg_inf and :nan are numbers. No table holds a NaN key, so reading one
  # finds nothing and only writing it is refused.
  @compile {:inline, to_writable_path!: 1}
  defp to_writable_path!(keys) do
    path = to_lua_path(keys)
    if :lists.member(:nan, path), do: raise(Lua.RuntimeException, "table index is NaN")
    if not Util.list_encoded?(path), do: path |> Enum.find(&(not Util.encoded?(&1))) |> Value.raise_key!()
    path
  end

  defp to_lua_path([]), do: []
  defp to_lua_path([root | keys]), do: [to_name(root) | Enum.map(keys, &to_lua_key/1)]

  defp to_name(name) when is_atom(name), do: Atom.to_string(name)
  defp to_name(name), do: name

  defp to_lua_key(key) when key in [:inf, :neg_inf, :nan], do: key
  defp to_lua_key(key) when is_atom(key), do: Atom.to_string(key)
  defp to_lua_key(key), do: key
end
