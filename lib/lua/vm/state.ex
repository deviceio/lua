defmodule Lua.VM.State do
  @moduledoc """
  Runtime state for the Lua VM.
  """

  alias Lua.VM.Limits
  alias Lua.VM.RuntimeError
  alias Lua.VM.Table

  @typedoc "A closure variable's id. See `cell_id/1`."
  @type cell_id :: {non_neg_integer(), reference()}

  # Instructions between clock reads while a deadline is set. `Lua.VM.Dispatcher`
  # repeats the number to avoid a compile-time dependency on this module.
  @deadline_stride 256

  # `call_stack`, `call_depth` and `open_upvalues` are control state, not
  # heap state. The interpreter keeps them here; the dispatcher threads
  # them as loop parameters (the same discipline as `instruction_count`
  # below) so an in-mode Lua call allocates no struct at all, and writes
  # them back into these fields whenever execution leaves the dispatch
  # loop — an `Executor` bridge, a native callback, a raise site. Anything
  # outside the loop that reads them (`debug.getinfo`, `error(msg, level)`,
  # traceback formatting, `check_call_depth!/1`) therefore still sees live
  # values.
  #
  # The settings and records that the executor and the dispatcher do not need
  # to run an instruction. They share one field of the struct because every
  # change of a struct copies all of its fields, so each field costs time in
  # every call and every table write. A write here costs more than a write to
  # a field of the struct, since it copies this map and then the struct. Some
  # library and host paths do write here (`rand_state` on every `math.random`,
  # `callback_mark` twice around each call of a two-argument host function) and
  # some read here (`max_table_elements` in `table` and `string` functions).
  # They pay that so that every other write is cheaper. Put a new field here
  # unless it is written or read on most steps.
  defstruct cold: %{
              max_nesting_depth: :infinity,
              max_source_bytes: :infinity,
              # Read only when decoding results to Elixir, never by the executor.
              max_decode_nodes: Limits.max_decode_nodes(),
              # The limits on the Elixir functions a script has made. See
              # `Lua.VM.FunctionSize`.
              max_shared_function_words: Limits.max_shared_function_words(),
              max_function_terms: Limits.max_function_terms(),
              max_table_elements: Limits.max_element_count(),
              # A reference set on the state a host callback is handed, so that an
              # error raised from a state made from it can be told apart from one
              # raised elsewhere. See `Lua.VM.ProtectedCall.leave_callback/3`.
              callback_mark: nil,
              # Seeded on first draw: a seed set here would be shared by every
              # VM built from the memoized bootstrap template.
              rand_state: nil,
              # The patterns `require` searches, `;` between them. Set by the host
              # with `Lua.set_lua_paths/2` and out of a script's reach; empty, the
              # default, searches no files.
              module_paths: "",
              # What the host lets scripts call, for `Lua.Sandbox.of/1`: what the
              # state started as (`:trusted`, `{:defaults, count}` for the default
              # paths, or a `Lua.Sandbox`) and the paths `Lua.sandbox/2` has
              # blocked since. A record only; the functions in `tables` are what a
              # script gets.
              sandbox: {:trusted, []},
              # The functions `Lua.sandbox/2` put in place of those it closed, for
              # the docs to know them by.
              sandbox_stubs: [],
              # The file system and the open files, a `Lua.VM.Files`, when the
              # sandbox gives scripts one. See `Lua.Sandbox.files/3`.
              files: nil,
              # Where `print` and `io.write` send what a script writes, when the
              # host gave `Lua.new/1` a `:stdout`. `nil` is the host's stdout.
              stdout: nil,
              # The API modules loaded, newest first, with what each set, for
              # `Lua.docs/1`. See `t:Lua.Doc.api/0`.
              apis: [],
              # Names of the modules `require` is loading. Control state: a
              # protected call that traps a failed load restores it.
              loading: %{}
            },
            call_stack: [],
            # The last call which the script did not write as a call, as
            # `{frames, caller}`: how many `call_stack` frames there were, and
            # what made it. Those frames are not the running function's callers
            # as a script counts them, so a level of `error` stops there.
            # `caller` is `:library` for a library function or the host calling
            # a Lua function, `:native` for one calling a library function,
            # `{line, source}` or `:unknown` for a metamethod or the iterator of
            # a `for`, and `:none` when there was no such call.
            call_floor: {0, :none},
            # Call depth tracked as an O(1) counter that moves in lockstep
            # with `call_stack` — `length(call_stack)` would be O(depth) per
            # call — plus host calls into Lua, which push no frame (see
            # `charge_call!/1`). `max_call_depth` bounds it; `:infinity` (the
            # default) means no limit. See `check_call_depth!/1`.
            call_depth: 0,
            # The levels of `call_depth` which have no `call_stack` frame, so
            # that the number of frames is known without counting them: see
            # `frame_count/1`. It moves with `call_depth`.
            host_depth: 0,
            max_call_depth: :infinity,
            # Ceiling for any single string the VM will build (`..` and the
            # string-building stdlib functions). Defaults to the practical
            # bound in `Lua.VM.Limits`. Embedders running the VM under a
            # process heap cap (`:max_heap_size`) should set this below that
            # cap so an allocation bomb is refused deterministically instead
            # of racing the GC-time heap check.
            max_string_bytes: Limits.max_string_bytes(),
            # `max_instructions` is the configured instruction ceiling; `:infinity`
            # (the default) means no limit. The running tally is NOT stored
            # here on the per-opcode hot path — it is threaded as a parameter
            # through the executor / dispatcher loops, mirroring the
            # `line`-off-State discipline so the default `:infinity` path
            # carries no per-instruction struct rebuild. See `tick!/2`.
            max_instructions: :infinity,
            # `instruction_count` carries the running tally ACROSS engine boundaries
            # only. The interpreter and dispatcher each thread their tally as
            # a loop parameter and stamp it here before leaving the loop; the
            # higher of the two is live (see `stamp_tally/2`). Never written
            # per opcode.
            instruction_count: 0,
            # When Lua must stop: a `System.monotonic_time(:millisecond)`
            # instant, `:infinity` (the default) for never, or `:passed` once
            # that instant has been found in the past. See `check_deadline!/1`.
            deadline: :infinity,
            # `true` while Lua code is running on this state (set by
            # `Lua.VM.execute/3` and by a top-level `Lua.call_function/3`).
            # A host callback re-entering Lua sees it and keeps charging the
            # running evaluation's budget; a call made with it `false` is a
            # new top-level evaluation and starts from a fresh budget.
            # `Lua.VM.GC` refuses to collect while it is `true`. `call_stack`
            # cannot serve instead: some native callbacks see it empty.
            running: false,
            metatables: %{},
            upvalue_cells: %{},
            open_upvalues: %{},
            tables: %{},
            userdata: %{},
            # One counter numbers tables, upvalue cells and userdata, so
            # everything allocated after a given point has a higher id.
            next_id: 0,
            private: %{},
            multi_return_count: 0,
            # The `_G` table reference. Globals storage lives in this table's
            # `data` map. Allocated by `new/0`. Plan A16: `_ENV` semantics
            # require globals to be a real Lua table so `_ENV` reassignment
            # can redirect global access.
            g_ref: nil,
            # The id that makes a running loop look at collecting. 2^58, which
            # no run allocates up to, when collection is not automatic: an integer
            # like the ids it is compared with, which the check on every return
            # does faster than it compares a number with an atom. Not in `gc`: it
            # is read there, and one key of this struct costs less than a key of a
            # map inside it. `Lua.VM.Dispatcher` repeats the number.
            gc_at: 0x0400_0000_0000_0000,
            # The collector's bookkeeping, in one field so that a state which never
            # collects copies one word for it. The write barrier reads `young_from`
            # and `remembered`.
            gc: %{
              young_from: 0,
              remembered: %{},
              # The private keys put since the last collection.
              private_written: %{},
              # How many allocations a running loop leaves between minor
              # collections, as the last one measured. `minor_after` at least.
              wait: 0,
              auto?: false,
              minor_after: 1_000,
              major_pause: 200,
              major_at: 0,
              run_major_at: 0,
              run_major_pin: 0,
              major_id: 0,
              # The collection a script asked for with `collectgarbage()`, which
              # waits for the next point that has the roots.
              requested: nil
            },
            # Memoizes parsed `string.format` templates (format string ->
            # compiled segment list) so a format string reused across calls —
            # the common `for ... string.format(FMT, ...)` loop shape — is
            # scanned and spec-parsed once, not every call. Threaded in the
            # struct (not ETS/process dictionary) to preserve value semantics;
            # bounded in `Lua.VM.Stdlib.String`.
            format_cache: %{}

  @typedoc false
  @type cold :: %{
          max_nesting_depth: pos_integer() | :infinity,
          max_source_bytes: pos_integer() | :infinity,
          max_decode_nodes: pos_integer() | :infinity,
          max_shared_function_words: pos_integer() | :infinity,
          max_function_terms: pos_integer() | :infinity,
          max_table_elements: pos_integer() | :infinity,
          callback_mark: reference() | nil,
          rand_state: :rand.state() | nil,
          module_paths: String.t(),
          sandbox: {:trusted | {:defaults, non_neg_integer()} | Lua.Sandbox.t(), [term()]},
          sandbox_stubs: [term()],
          files: struct() | nil,
          stdout: (binary() -> term()) | nil,
          apis: [Lua.Doc.api()],
          loading: %{optional(binary()) => true}
        }

  @type t :: %__MODULE__{
          cold: cold(),
          call_stack: list(),
          call_floor: {non_neg_integer(), :none | :library | :native | :unknown | {non_neg_integer(), binary()}},
          call_depth: non_neg_integer(),
          host_depth: non_neg_integer(),
          max_call_depth: pos_integer() | :infinity,
          max_string_bytes: pos_integer() | :infinity,
          max_instructions: pos_integer() | :infinity,
          instruction_count: non_neg_integer(),
          deadline: integer() | :infinity | :passed,
          running: boolean(),
          metatables: map(),
          upvalue_cells: %{optional(cell_id()) => term()},
          tables: %{optional(non_neg_integer()) => Table.t()},
          userdata: %{optional(non_neg_integer()) => term()},
          next_id: non_neg_integer(),
          private: map(),
          multi_return_count: non_neg_integer(),
          g_ref: nil | {:tref, non_neg_integer()},
          gc_at: non_neg_integer(),
          gc: %{
            young_from: non_neg_integer(),
            remembered: %{optional(non_neg_integer()) => true},
            private_written: %{optional(term()) => true},
            wait: non_neg_integer(),
            auto?: boolean(),
            minor_after: pos_integer(),
            major_pause: pos_integer(),
            major_at: non_neg_integer(),
            run_major_at: non_neg_integer(),
            run_major_pin: non_neg_integer(),
            major_id: non_neg_integer(),
            requested: nil | :major | :step
          },
          format_cache: %{optional(binary()) => list()}
        }

  @doc """
  Creates a new VM state.

  Allocates an empty `_G` table to hold globals.
  """
  @spec new() :: t()
  def new do
    state = %__MODULE__{}
    {g_ref, state} = alloc_table(state)
    %{state | g_ref: g_ref}
  end

  @doc """
  Guards against unbounded recursion.

  Raises a Lua `"stack overflow"` runtime error when the call depth has
  reached `max_call_depth`. Call it immediately before pushing a frame
  onto `call_stack`.

  No-op when depth is under the limit or when `max_call_depth` is
  `:infinity` (the default). The clauses are ordered so both common cases
  resolve in a single function-head match with no struct rebuild.
  """
  @spec check_call_depth!(t()) :: :ok
  def check_call_depth!(%__MODULE__{max_call_depth: :infinity}), do: :ok
  def check_call_depth!(%__MODULE__{call_depth: depth, max_call_depth: max}) when depth < max, do: :ok

  def check_call_depth!(%__MODULE__{call_stack: call_stack} = state) do
    raise RuntimeError, value: "stack overflow", call_stack: call_stack, state: state
  end

  @doc """
  Charges one instruction against the budget and returns the new tally.

  Guards against unbounded CPU work within a single evaluation by folding
  the running-tally increment and the budget check into one call. Call it
  at loop back-edges and call boundaries — never per opcode — so the
  default `:infinity` path stays free of per-instruction cost.

  The tally is threaded as a parameter, not stored in `%State{}`. When
  `max_instructions` is `:infinity` (the default) this is a true no-op: it returns
  the tally unchanged in a single function-head match, doing no arithmetic
  and rebuilding no struct, so the default path's only per-boundary cost is
  this one call. When a finite budget is set it increments the tally and,
  once the new tally reaches `max_instructions`, raises a catchable Lua
  `"instruction budget exceeded"` runtime error. The clauses are ordered so
  both the `:infinity` and under-budget cases resolve in function-head
  matches.

  The raise reuses the same `Lua.VM.RuntimeError` used by `"stack
  overflow"`, carrying the raise-time `state:` so `pcall`/`xpcall` recover
  heap effects for free. The live tally is stamped into that `state:` (the
  threaded `instruction_count` is not otherwise in `%State{}`), so `unwind_to/2` can
  carry it forward and a caught budget error stays spent — a protected call
  cannot refund the work it burned.

  When `state.instruction_count` is ahead of the threaded tally, the tick
  starts from it.

  While a deadline is set the tally advances too, and the clock is read when
  it reaches a multiple of `deadline_stride/0`. Work charged to the budget can
  step over a multiple, but it is only done by native functions, and the
  executor reads the clock before each of those.
  """
  @spec tick!(t(), non_neg_integer()) :: non_neg_integer()
  def tick!(%__MODULE__{max_instructions: :infinity, deadline: :infinity}, instruction_count), do: instruction_count

  def tick!(%__MODULE__{instruction_count: recorded} = state, instruction_count) when recorded > instruction_count,
    do: tick!(state, recorded)

  def tick!(%__MODULE__{max_instructions: max, deadline: :infinity}, instruction_count) when instruction_count + 1 < max,
    do: instruction_count + 1

  def tick!(%__MODULE__{deadline: :passed} = state, instruction_count),
    do: deadline_exceeded!(%{state | instruction_count: instruction_count + 1})

  def tick!(%__MODULE__{max_instructions: max} = state, instruction_count) when instruction_count + 1 < max do
    instruction_count = instruction_count + 1

    if rem(instruction_count, @deadline_stride) == 0 do
      check_deadline!(%{state | instruction_count: instruction_count})
    end

    instruction_count
  end

  def tick!(%__MODULE__{call_stack: call_stack} = state, instruction_count) do
    instruction_count = instruction_count + 1

    raise RuntimeError,
      value: "instruction budget exceeded",
      call_stack: call_stack,
      state: %{state | instruction_count: instruction_count}
  end

  @doc """
  Raises a catchable `"deadline exceeded"` error if the deadline has passed,
  and otherwise returns `state`.

  The raise-time `state:` is marked `:passed`, so every later check raises
  without reading the clock, and `unwind_to/2` keeps the mark across a
  protected call.
  """
  @spec check_deadline!(t()) :: t()
  def check_deadline!(%__MODULE__{deadline: :infinity} = state), do: state
  def check_deadline!(%__MODULE__{deadline: :passed} = state), do: deadline_exceeded!(state)

  def check_deadline!(%__MODULE__{deadline: deadline} = state) do
    if System.monotonic_time(:millisecond) >= deadline, do: deadline_exceeded!(state), else: state
  end

  defp deadline_exceeded!(%__MODULE__{call_stack: call_stack} = state) do
    raise RuntimeError, value: "deadline exceeded", call_stack: call_stack, state: %{state | deadline: :passed}
  end

  @doc false
  def deadline_stride, do: @deadline_stride

  @doc """
  Stamps a loop-carried tally into the struct unless the struct's count is higher.
  """
  @spec stamp_tally(t(), non_neg_integer()) :: t()
  def stamp_tally(%__MODULE__{instruction_count: recorded} = state, instruction_count) when recorded >= instruction_count,
    do: state

  def stamp_tally(%__MODULE__{} = state, instruction_count), do: %{state | instruction_count: instruction_count}

  @doc """
  Charges a host call into a function value as one tick and one `call_depth`
  level, without a `call_stack` frame. The caller restores `call_depth`.
  """
  @spec charge_call!(t()) :: t()
  def charge_call!(
        %__MODULE__{max_instructions: :infinity, deadline: :infinity, max_call_depth: max, call_depth: call_depth} = state
      )
      when call_depth < max, do: %{state | call_depth: call_depth + 1, host_depth: state.host_depth + 1}

  def charge_call!(
        %__MODULE__{
          max_instructions: limit,
          deadline: :infinity,
          instruction_count: tally,
          max_call_depth: max,
          call_depth: call_depth
        } = state
      )
      when tally + 1 < limit and call_depth < max,
      do: %{state | instruction_count: tally + 1, call_depth: call_depth + 1, host_depth: state.host_depth + 1}

  # Every call checks the deadline: a library function running callbacks may
  # pass no other check.
  def charge_call!(%__MODULE__{} = state), do: state |> check_deadline!() |> count_call!()

  defp count_call!(%__MODULE__{max_call_depth: :infinity, instruction_count: recorded} = state),
    do: unframed_call(state, tick!(state, recorded))

  defp count_call!(%__MODULE__{call_depth: call_depth, max_call_depth: max, instruction_count: recorded} = state)
       when call_depth < max, do: unframed_call(state, tick!(state, recorded))

  defp count_call!(%__MODULE__{instruction_count: recorded} = state) do
    ticked_state = %{state | instruction_count: tick!(state, recorded)}
    check_call_depth!(ticked_state)
  end

  defp unframed_call(%{call_depth: depth, host_depth: host} = state, tally),
    do: %{state | instruction_count: tally, call_depth: depth + 1, host_depth: host + 1}

  @doc false
  # The number of `call_stack` frames, in constant time.
  @spec frame_count(t()) :: non_neg_integer()
  def frame_count(%__MODULE__{call_depth: depth, host_depth: host}), do: depth - host

  @doc """
  Recovers the state a protected call should continue with after trapping
  an error.

  Lua 5.3 §2.3: an error aborts the protected call, but heap effects made
  before it — global writes, table mutations, upvalue-cell assignments,
  metatable changes — are kept. Only control state unwinds. Accordingly,
  heap fields come from `raised` (the state captured at the raise site,
  ferried out on the exception's `:state` field) while control fields are
  restored from `entry` (the state at protected-call entry):

  | kept from `raised` (heap)              | restored from `entry` (control) |
  |----------------------------------------|---------------------------------|
  | `tables`, `userdata`, `next_id`        | `call_stack`, `call_depth`, `host_depth` |
  | `upvalue_cells`                          | `open_upvalues`                 |
  | `metatables`, `upvalue_cells`, `private` | `multi_return_count`          |
  | `rand_state`                           | `loading`                       |
  | `gc`, `sandbox`, `files`, `apis`       | `callback_mark`                 |

  The collector's bookkeeping in `gc` (`young_from` and `remembered`)
  describes the heap, so it travels with the heap fields.
  Restoring any of it from `entry` could disagree with `raised.tables` and let
  the next minor collection free objects that are still live.

  The instruction tally `instruction_count` is also carried forward (monotonic max), not
  reset to the entry value: the work a protected call burned must still count
  against the one per-evaluation `:max_instructions` budget, so wrapping heavy work in
  `pcall` (or looping over `pcall`) cannot escape the cap.

  Keeping `upvalue_cells` while restoring `open_upvalues` matches reference
  upvalue semantics: cells captured before the protected call keep their
  mutated values, while cells opened by the unwound frames become
  unreachable garbage.

  `deadline` is restored from `entry`, except that a deadline found `:passed`
  stays passed: trapping the error gives no more time.

  When no raise-time state was captured (`raised` is `nil`, e.g. the error
  came from outside Lua execution), falls back to `entry` unchanged.
  """
  @spec unwind_to(t(), t() | nil) :: t()
  def unwind_to(%__MODULE__{} = entry, nil), do: entry

  def unwind_to(%__MODULE__{} = entry, %__MODULE__{} = raised) do
    %{
      entry
      | tables: raised.tables,
        userdata: raised.userdata,
        next_id: raised.next_id,
        metatables: raised.metatables,
        upvalue_cells: raised.upvalue_cells,
        private: raised.private,
        gc: raised.gc,
        cold: carried_cold(entry.cold, raised.cold),
        instruction_count: max(entry.instruction_count, raised.instruction_count),
        deadline: kept_deadline(entry.deadline, raised.deadline)
    }
  end

  # What a protected call keeps from the raise. Most errors change none of it, and
  # then the map already held serves.
  # `apis` describes functions in `tables`, so it goes where they go.
  defp carried_cold(%{rand_state: rand, sandbox: sandbox, files: files, apis: apis} = entry, %{
         rand_state: rand,
         sandbox: sandbox,
         files: files,
         apis: apis
       }), do: entry

  defp carried_cold(entry, raised) do
    %{
      entry
      | rand_state: raised.rand_state,
        sandbox: raised.sandbox,
        sandbox_stubs: raised.sandbox_stubs,
        files: raised.files,
        apis: raised.apis
    }
  end

  defp kept_deadline(_entry, :passed), do: :passed
  defp kept_deadline(entry, _raised), do: entry

  @doc false
  # Runs `fun`, which returns `{result, state}`, for a library function or the
  # host calling into Lua without `Executor.call_function/3`: see `call_floor`.
  @spec above_floor(t(), (t() -> {term(), t()})) :: {term(), t()}
  def above_floor(%__MODULE__{call_floor: floor} = state, fun) do
    {result, state} = fun.(%{state | call_floor: {frame_count(state), :library}})
    {result, %{state | call_floor: floor}}
  end

  @doc """
  Returns the `_G` table reference.
  """
  @spec g_ref(t()) :: {:tref, non_neg_integer()}
  def g_ref(%__MODULE__{g_ref: g_ref}), do: g_ref

  @doc """
  Sets a global variable in the VM state.

  Writes into the `_G` table's data map. Globals storage lives entirely
  inside the `_G` table since Plan A16 (Lua 5.3 `_ENV` semantics).
  """
  @spec set_global(t(), binary(), term()) :: t()
  def set_global(%__MODULE__{g_ref: g_ref} = state, name, value) when is_binary(name) and not is_nil(g_ref) do
    update_table(state, g_ref, fn table -> Table.put(table, name, value) end)
  end

  @doc """
  Sets a batch of global variables, left to right, in one `_G` update.

  Equivalent to folding `set_global/3` over `pairs`, but the surrounding
  `%State{}` and its `tables` map are rebuilt once instead of once per name —
  which is what installing the standard library's several dozen globals used
  to cost.
  """
  @spec set_globals(t(), [{binary(), term()}]) :: t()
  def set_globals(%__MODULE__{g_ref: g_ref} = state, pairs) when is_list(pairs) and not is_nil(g_ref) do
    update_table(state, g_ref, fn table -> Table.put_many(table, pairs) end)
  end

  @doc """
  Reads a global variable from the VM state. Returns `nil` if unset.
  """
  @spec get_global(t(), binary()) :: term()
  def get_global(%__MODULE__{g_ref: g_ref} = state, name) when is_binary(name) and not is_nil(g_ref) do
    table = get_table(state, g_ref)
    Map.get(table.data, name)
  end

  @doc """
  Returns the underlying globals data map (read-only convenience).

  Equivalent to `state._G.data`. Avoid using this for state mutation —
  use `set_global/3` instead so that future invariants stay consistent.
  """
  @spec globals(t()) :: map()
  def globals(%__MODULE__{g_ref: g_ref} = state) when not is_nil(g_ref) do
    table = get_table(state, g_ref)
    table.data
  end

  @doc """
  Registers a native Elixir function as a global in the VM state.

  The function should accept `(args, state)` and return `{results, state}`,
  where `args` is a list of Lua values and `results` is a list of return values.
  """
  @spec register_function(t(), binary(), (list(), t() -> {list(), t()})) :: t()
  def register_function(%__MODULE__{} = state, name, fun) when is_binary(name) and is_function(fun) do
    set_global(state, name, {:native_func, fun})
  end

  @doc """
  Allocates a fresh table in the state, returning `{{:tref, id}, new_state}`.
  """
  @spec alloc_table(t(), map()) :: {{:tref, non_neg_integer()}, t()}
  def alloc_table(state, data \\ %{}) do
    id = state.next_id
    # Use Table.from_data so the iteration `order` list mirrors the
    # initial map's keys. Stdlib tables (math, string, etc.) are built
    # via this path with non-empty data and need a sane iteration order.
    table = Table.from_data(data)
    state = %{state | tables: Map.put(state.tables, id, table), next_id: id + 1}
    {{:tref, id}, state}
  end

  @doc """
  Fetches a table by reference.
  """
  @spec get_table(t(), {:tref, non_neg_integer()}) :: Table.t()
  def get_table(state, {:tref, id}) do
    fetch_table!(state, id)
  end

  @doc """
  The table with `id`, raising if a collection has freed it.

  Every read of `state.tables` by id goes through a match that raises through
  `dangling_table!/1`: the default `KeyError` would print the whole heap.
  """
  @spec fetch_table!(t(), non_neg_integer()) :: Table.t()
  # Inlined so that `get_table/2` and `update_table/3`, on the path of every
  # table constructor and host lookup, do not pay for a call.
  @compile {:inline, fetch_table!: 2, put_table: 3}
  def fetch_table!(%__MODULE__{tables: tables} = state, id) do
    case tables do
      %{^id => table} -> table
      _ -> dangling_table!(state)
    end
  end

  @doc """
  Updates a table in-place via a function.
  """
  @spec update_table(t(), {:tref, non_neg_integer()}, (Table.t() -> Table.t())) :: t()
  def update_table(state, {:tref, id}, fun) do
    put_table(state, id, fun.(fetch_table!(state, id)))
  end

  @doc """
  Stores `table` under `id`, recording the write for `Lua.VM.GC`.

  Every write to an existing table must go through here (or
  `update_table/3`): a minor collection traces young objects only from
  the tables this barrier remembers, so a write that bypasses it can let
  a live young table be freed. Writes to young tables, and repeat writes
  to an already remembered one, resolve in a function-head guard.
  """
  @spec put_table(t(), non_neg_integer(), Table.t()) :: t()
  def put_table(%__MODULE__{gc: %{young_from: young_from}} = state, id, table) when id >= young_from do
    %{state | tables: :maps.put(id, table, state.tables)}
  end

  def put_table(%__MODULE__{gc: %{remembered: remembered}} = state, id, table) when is_map_key(remembered, id) do
    %{state | tables: :maps.put(id, table, state.tables)}
  end

  def put_table(%__MODULE__{} = state, id, table) do
    %{
      state
      | tables: :maps.put(id, table, state.tables),
        gc: %{state.gc | remembered: :maps.put(id, true, state.gc.remembered)}
    }
  end

  @doc """
  Raises for a closure variable that is not in the heap.

  A collection removes one that only the host could still reach: the function
  was held by the host alone, so nothing marked what it closed over. A function
  taken from another state names whatever this state keeps under the same id, as
  a table reference does, so this is raised only when it keeps no cell there.
  """
  @spec dangling_cell!(t()) :: no_return()
  def dangling_cell!(%__MODULE__{} = state), do: dangling!(state, "a function whose captured variables are")

  @doc """
  Raises for a table reference with no table in the heap. See `dangling_cell!/1`.
  """
  @spec dangling_table!(t()) :: no_return()
  def dangling_table!(%__MODULE__{} = state), do: dangling!(state, "a table that is")

  # The message must hold however the value went missing, and must say nothing
  # about what the heap holds: a host logs it.
  defp dangling!(state, what) do
    raise RuntimeError,
      value:
        "cannot use #{what} not in this Lua state: a collection frees what the script cannot reach " <>
          "(to keep a value held outside the state, store it in a global or pass it in Lua.gc/2's :keep)",
      state: state
  end

  @doc """
  Removes an upvalue cell that nothing will read again.

  The only way to drop a cell outside `Lua.VM.GC`.
  """
  @spec delete_cell(t(), cell_id()) :: t()
  def delete_cell(%__MODULE__{upvalue_cells: cells} = state, id) do
    %{state | upvalue_cells: Map.delete(cells, id)}
  end

  @doc """
  Allocates an upvalue cell holding `value`, returning `{id, new_state}`.

  A closure holds the ids of its cells in its upvalue tuple. Anything else that
  holds one, such as a native function's environment, must hold it as
  `{:upvalue_cell, id}`: `Lua.VM.GC` does not follow a bare id.
  """
  @spec alloc_cell(t(), term()) :: {cell_id(), t()}
  def alloc_cell(%__MODULE__{next_id: next_id, upvalue_cells: cells} = state, value) do
    id = cell_id(next_id)
    {id, %{state | upvalue_cells: Map.put(cells, id, value), next_id: next_id + 1}}
  end

  @doc """
  The id of the cell made when the state's counter reads `number`.

  The number says how old the cell is, and no other cell of the state has it.
  The reference is unique across states, nodes and restarts, so a function used
  on a state that did not make it finds nothing, instead of another function's
  variable. Ids order by age: an integer sorts before a reference.
  """
  @spec cell_id(non_neg_integer()) :: cell_id()
  def cell_id(number), do: {number, make_ref()}

  @doc "Sorts after every cell numbered below `number`, and before all the others."
  @spec cell_floor(non_neg_integer()) :: {non_neg_integer(), 0}
  def cell_floor(number), do: {number, 0}

  @doc """
  Allocates userdata and returns a reference.

  Userdata stores arbitrary Elixir terms that can be passed through Lua
  but not directly manipulated by Lua code.
  """
  @spec alloc_userdata(t(), term()) :: {{:udref, non_neg_integer()}, t()}
  def alloc_userdata(state, value) do
    id = state.next_id

    state = %{
      state
      | userdata: Map.put(state.userdata, id, value),
        next_id: id + 1
    }

    {{:udref, id}, state}
  end

  @doc """
  Gets userdata by reference.
  """
  @spec get_userdata(t(), {:udref, non_neg_integer()}) :: term()
  def get_userdata(state, {:udref, id}) do
    case state.userdata do
      %{^id => value} -> value
      _ -> dangling!(state, "userdata that is")
    end
  end

  @doc """
  Stores a private value not exposed to Lua.
  """
  @spec put_private(t(), term(), term()) :: t()
  def put_private(%__MODULE__{gc: %{young_from: 0}} = state, key, value) do
    %{state | private: Map.put(state.private, key, value)}
  end

  # After a collection, `Lua.VM.GC` reads again only what was put since.
  def put_private(%__MODULE__{gc: gc} = state, key, value) do
    %{
      state
      | private: Map.put(state.private, key, value),
        gc: %{gc | private_written: Map.put(gc.private_written, key, true)}
    }
  end

  @doc """
  Retrieves a private value. Raises `KeyError` if the key doesn't exist.
  """
  @spec get_private(t(), term()) :: term()
  def get_private(%__MODULE__{} = state, key) do
    Map.fetch!(state.private, key)
  end

  @doc """
  Deletes a private value.
  """
  @spec delete_private(t(), term()) :: t()
  def delete_private(%__MODULE__{gc: gc} = state, key) do
    %{
      state
      | private: Map.delete(state.private, key),
        gc: %{gc | private_written: Map.delete(gc.private_written, key)}
    }
  end
end
