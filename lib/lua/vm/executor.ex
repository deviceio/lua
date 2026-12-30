defmodule Lua.VM.Executor do
  @moduledoc """
  Instruction executor for the Lua VM.

  Fully tail-recursive CPS dispatch loop. The do_execute/8 function never
  grows the Erlang call stack for Lua-to-Lua function calls or control flow.

  Signature: do_execute(instructions, registers, upvalues, proto, state, cont, frames, line, instruction_count)

    cont   — continuation stack: list of instruction lists or loop/CPS markers
    frames — call frame stack: saved caller context for each active Lua call
    line   — current source line (threaded to avoid State struct allocation)
    instruction_count  — running instruction tally for the `:max_instructions` budget, threaded
             as a parameter (not stored in `%State{}`) for the same reason
             `line` is: it would otherwise force a struct rebuild on the hot
             path. Incremented only at loop back-edges and call boundaries —
             never per opcode — so the default `:infinity` budget is free.
  """

  import Lua.VM.Special, only: [is_special: 1, is_lua_number: 1]

  alias Lua.VM.Dispatcher
  alias Lua.VM.ErrorLevel
  alias Lua.VM.GC
  alias Lua.VM.InternalError
  alias Lua.VM.Limits
  alias Lua.VM.Numeric
  alias Lua.VM.Position
  alias Lua.VM.RuntimeError
  alias Lua.VM.Special
  alias Lua.VM.State
  alias Lua.VM.Table
  alias Lua.VM.TypeError
  alias Lua.VM.Value

  @metamethod_chain_limit 200
  @hops_per_charge Limits.work_per_instruction()

  # ── Source position bridge for native callbacks ───────────────────────────
  #
  # In-executor raise sites get `line` / `proto.source` threaded as args
  # through their helpers — see e.g. `safe_add/4`. Native callbacks
  # (`assert`, `error`, stdlib type checks) don't have access to those
  # because they're plain `(args, state)` Elixir functions.
  #
  # To bridge: at the `:native_func` call dispatch, the executor stashes
  # the calling line and source in the process dictionary. Native code
  # reads them via `current_position/0`. After the native call returns
  # (or raises), the previous values are restored so nested invocations
  # don't see each other's positions.
  #
  # The cost on the success path is one `Process.put` and one `Process.delete`
  # per native function invocation — far less than per `:source_line`
  # opcode, which would fire ~5M times in a recursive workload like fib.

  # An atom: the process dictionary hashes any other kind of key term by term, at
  # each of the three or four operations that a native call makes.
  @position_key Module.concat(__MODULE__, Position)
  @unset :__unset__

  @doc """
  Returns the current Lua source position recorded by the executor.

  Returns `{line, source}` if a native callback is executing inside a
  Lua chunk (or just was), or `{nil, nil}` outside any execution.

  Used by raise sites in `Lua.VM.Stdlib` and other native helpers to
  attach `line` / `source` to runtime exceptions without threading them
  through every helper signature.
  """
  @spec current_position() :: {nil | integer(), nil | binary()}
  def current_position do
    case Process.get(@position_key) do
      nil -> {nil, nil}
      pos -> pos
    end
  end

  @doc """
  Executes instructions with the given register file and state.

  Returns {results, final_registers, final_state}.

  Saves and restores any prior `current_position/0` snapshot so nested
  executions (e.g. an Elixir callback that itself calls `Lua.eval!`)
  don't leak source positions into each other.

  Likewise saves and restores `state.open_upvalues` so that a nested
  execution's upvalue cells — keyed by register index — cannot collide
  with the caller's. Without this, a `require` that runs a module body
  containing closures over its top-level locals would leak those cells
  back to the caller; the caller's later closures would then reuse the
  stale cells by register index, aliasing the caller's locals to
  unrelated inner values.
  """
  @spec execute([tuple()], tuple(), list(), map(), State.t()) ::
          {list(), tuple(), State.t()}
  def execute(instructions, registers, upvalues, proto, state) do
    prev = Process.get(@position_key, @unset)
    saved_open_upvalues = state.open_upvalues

    try do
      state = %{state | open_upvalues: %{}}

      gc_at = state.gc_at

      {results, regs, state} =
        do_execute(instructions, registers, upvalues, proto, state, [], state.next_id, 0, state.instruction_count)

      # Also reached by a callback that runs a chunk, from inside another loop.
      {results, regs, keep_check_due(%{state | open_upvalues: saved_open_upvalues}, gc_at)}
    rescue
      # Backstop net: any raise site missed by the per-site annotations
      # still ferries out at least this frame's entry state, bounding the
      # loss to in-frame mutations of the innermost unannotated frame.
      e -> reraise annotate_frame_state(e, state), __STACKTRACE__
    after
      restore_position(prev)
    end
  end

  defp set_position(line, source) do
    # Single tuple in the process dict keeps the position bridge to one
    # `Process.put`/`Process.get` pair per native callback instead of two.
    Process.put(@position_key, {line, source})
  end

  defp restore_position(@unset), do: Process.delete(@position_key)
  defp restore_position(pos), do: Process.put(@position_key, pos)

  @doc false
  # Ferries the freshest state at an execution boundary out on VM
  # exceptions, so protected calls (pcall/xpcall) can keep heap effects
  # made before the error — see `Lua.VM.State.unwind_to/2`.
  #
  # Only fills the `:state` field when it's empty: an exception annotated
  # deeper in the call tree already carries a fresher snapshot than any
  # enclosing boundary's. Non-VM exceptions (no `:state` key) pass through
  # untouched. Runs only on the error path — the happy path never pays.
  # Public (but undocumented) so `Lua.VM.Dispatcher`'s frame boundary can
  # use the same net.
  @spec annotate_frame_state(Exception.t(), State.t()) :: Exception.t()
  def annotate_frame_state(%{state: nil} = e, %State{} = state), do: %{e | state: state}
  def annotate_frame_state(%{state: %State{}} = e, _state), do: e

  # An exception with no `:state` of its own (a host function's, or an Elixir
  # exception nobody converted) still has to take the work done before it to
  # the protected call that traps it. The innermost frame's state wins.
  def annotate_frame_state(e, %State{} = state), do: Map.put_new(e, :__lua_state__, state)

  @doc """
  Calls a function value, or a value with a `__call` metamethod, from host
  code (`pcall`, metamethods, stdlib callbacks).

  The callee is charged as one call against `:max_instructions` and
  `:max_call_depth`, native functions included. Returns `{results, final_state}`.
  """
  @spec call_function(term(), list(), State.t()) :: {list(), State.t()}
  def call_function(callee, args, state), do: call_resolving_call_metamethod(callee, args, state, 0)

  @doc false
  # Whether a value which is not a function can be called through `__call`.
  def call_metamethod?(value, state), do: lookup_metamethod(value, "__call", state) != nil

  # A `__call` which is a Lua function, or one which resolves through another.
  defp call_metamethod_of_call({tag, _, _} = closure, args, state, proto, line)
       when tag in [:lua_closure, :compiled_closure], do: call_at_floor(closure, args, state, proto, line)

  defp call_metamethod_of_call(callee, args, state, _proto, _line),
    do: call_resolving_call_metamethod(callee, args, state, 1)

  # A call which the VM makes for the script and not a library function: a
  # metamethod, or the iterator of a `for`. `proto` and `line` say where the
  # script made it, when that is known.
  defp call_from_script(callee, args, state, proto \\ :unknown, line \\ nil)

  defp call_from_script({tag, _, _} = closure, args, state, proto, line) when tag in [:lua_closure, :compiled_closure],
    do: call_at_floor(closure, args, state, proto, line)

  defp call_from_script(callee, args, state, _proto, _line), do: call_function(callee, args, state)

  # The callee gets no call frame: see `Lua.VM.ErrorLevel`. A call which
  # returns pays nothing for that: what it needs is put together when it raises.
  # `caller` is as `Lua.VM.ErrorLevel.stop/3` takes it, or the prototype or the
  # source which made the call at `line`.
  defp call_at_floor(callee, args, state, caller, line \\ nil) do
    charge_and_call(callee, args, state)
  catch
    :error, %{error_level: %{}} = error ->
      stopped = ErrorLevel.stop(error, state.call_stack, caller_at(caller, line))
      :erlang.raise(:error, stopped, __STACKTRACE__)

    :error, %{lua_value: message} = error when caller == :native and is_binary(message) ->
      :erlang.raise(:error, ErrorLevel.direct(error, callee), __STACKTRACE__)
  end

  defp caller_at(%{source: source}, line), do: {line, source}
  defp caller_at(source, line) when is_binary(source) and is_integer(line) and line > 0, do: {line, source}
  defp caller_at(source, _line) when is_binary(source) or is_nil(source), do: :unknown
  defp caller_at(caller, _line), do: caller

  # For a native function that calls back many times and keeps no table, closure
  # or userdata that a call made. `floor` is `next_id` from before the first
  # call, so that a later call may free what an earlier one left behind.
  @doc false
  @spec call_callback(term(), list(), State.t(), non_neg_integer()) :: {list(), State.t()}
  def call_callback(
        {tag, _, _} = closure,
        args,
        %State{max_instructions: :infinity, deadline: :infinity, max_call_depth: :infinity} = state,
        floor
      )
      when tag in [:lua_closure, :compiled_closure], do: enter_closure(closure, args, state, floor)

  def call_callback({tag, _, _} = closure, args, %State{call_depth: depth} = state, floor)
      when tag in [:lua_closure, :compiled_closure] do
    {results, new_state} = enter_closure(closure, args, State.charge_call!(state), floor)
    {results, %{new_state | call_depth: depth}}
  end

  def call_callback(callee, args, state, _floor), do: call_function(callee, args, state)

  @doc false
  @spec call_function_uncharged(term(), list(), State.t()) :: {list(), State.t()}
  def call_function_uncharged({:compiled_closure, callee_proto, callee_upvalues}, args, state),
    do: Dispatcher.execute(callee_proto, args, callee_upvalues, state)

  def call_function_uncharged({:lua_closure, _, _} = closure, args, state),
    do: enter_closure(closure, args, state, state.next_id)

  # The rescue annotates escaping VM exceptions with this call's entry
  # state (the freshest state any stdlib raise site could have seen), so
  # protected calls can keep heap effects made before the error without
  # every bad-argument check threading state into its raise. Innermost
  # annotation wins — see `annotate_frame_state/2`.
  def call_function_uncharged({:native_func, fun}, args, state) do
    state = check_deadline(state)

    case fun.(args, state) do
      {results, %State{} = new_state} when is_list(results) ->
        {results, new_state}

      {results, %State{} = new_state} ->
        {List.wrap(results), new_state}
    end
  rescue
    e -> reraise annotate_frame_state(e, state), __STACKTRACE__
  end

  # `pin` is the id below which the new loop frees nothing. Inlined so that a
  # call costs no more for going through here.
  @compile {:inline, enter_closure: 4}
  defp enter_closure({:lua_closure, callee_proto, callee_upvalues}, args, %{gc_at: gc_at} = state, pin) do
    callee_regs =
      Tuple.duplicate(nil, max(callee_proto.max_registers, callee_proto.param_count))

    callee_regs =
      args
      |> Enum.with_index()
      |> Enum.reduce(callee_regs, fn {arg, i}, regs ->
        if i < callee_proto.param_count, do: put_elem(regs, i, arg), else: regs
      end)

    callee_proto =
      if callee_proto.is_vararg do
        %{callee_proto | varargs: Enum.drop(args, callee_proto.param_count)}
      else
        callee_proto
      end

    saved_open_upvalues = state.open_upvalues

    try do
      state = %{state | open_upvalues: %{}}

      # Seed the interpreter tally from the budget carried across the boundary
      # so an alternating-engine call chain accumulates against one budget
      # rather than resetting here. The terminal writes the final tally back
      # into `state.instruction_count` (see `finish_instructions/2`).
      {results, _callee_regs, state} =
        do_execute(
          callee_proto.instructions,
          callee_regs,
          callee_upvalues,
          callee_proto,
          state,
          [],
          pin,
          0,
          state.instruction_count
        )

      state = %{state | open_upvalues: saved_open_upvalues}
      {results, keep_check_due(state, gc_at)}
    rescue
      # Backstop net: a raise site missed by the per-site annotations still
      # ferries out at least this frame's entry state, bounding the loss to
      # in-frame mutations of the innermost unannotated frame.
      e -> reraise annotate_frame_state(e, state), __STACKTRACE__
    end
  end

  defp enter_closure({:compiled_closure, callee_proto, callee_upvalues}, args, %{gc_at: gc_at} = state, pin) do
    # Compiled callees route through the dispatcher. The dispatcher manages
    # its own register file setup and vararg routing, and isolates open
    # upvalues by threading them as a dispatch-loop parameter seeded empty
    # at this boundary — `Dispatcher.execute/5` mirrors the semantics of
    # the clause above for the bytecode-encoded path.
    {results, state} = Dispatcher.execute(callee_proto, args, callee_upvalues, state, pin)
    {results, keep_check_due(state, gc_at)}
  end

  # A loop run from inside another one moves the check on to where it will next
  # collect, and it cannot free what the outer loop made. So the outer loop's
  # check comes due no later than it did before.
  @compile {:inline, keep_check_due: 2}
  defp keep_check_due(%{gc_at: at} = state, outer_at) when at <= outer_at, do: state
  defp keep_check_due(state, outer_at), do: %{state | gc_at: outer_at}

  # No release on raise: the trapping pcall restores `call_depth` from its entry state.
  defp charge_and_call(
         function,
         args,
         %State{max_instructions: :infinity, deadline: :infinity, max_call_depth: :infinity} = state
       ), do: call_function_uncharged(function, args, state)

  defp charge_and_call(function, args, %State{call_depth: depth} = state) do
    {results, new_state} = call_function_uncharged(function, args, State.charge_call!(state))
    {results, %{new_state | call_depth: depth}}
  end

  defp call_resolving_call_metamethod({tag, _, _} = closure, args, state, _)
       when tag in [:lua_closure, :compiled_closure], do: call_at_floor(closure, args, state, :library)

  # What a native function raises here names no line, as no calling instruction
  # is at hand. That covers a native used as a metamethod, although reference Lua
  # does name a line for some of those.
  defp call_resolving_call_metamethod({:native_func, _} = native, args, state, _hops) do
    call_at_floor(native, args, state, :native)
  rescue
    e -> reraise Position.bare(e), __STACKTRACE__
  end

  defp call_resolving_call_metamethod(_callee, _args, state, hops) when hops >= @metamethod_chain_limit,
    do: raise_call_chain_too_long(state)

  defp call_resolving_call_metamethod(callee, args, state, hops) do
    case lookup_metamethod(callee, "__call", state) do
      nil -> raise_call_error(callee, state)
      call_metamethod -> call_resolving_call_metamethod(call_metamethod, [callee | args], state, hops + 1)
    end
  end

  defp raise_call_chain_too_long(state) do
    raise RuntimeError, value: "'__call' chain too long; possible loop", state: state
  end

  defp raise_call_error(nil, state) do
    raise TypeError,
      value: "attempt to call a nil value",
      error_kind: :call_nil,
      value_type: nil,
      state: state
  end

  defp raise_call_error(value, state) do
    raise TypeError,
      value: "attempt to call a #{Value.type_name(value)} value",
      error_kind: :call_non_function,
      value_type: value_type(value),
      state: state
  end

  # ── Bridges for Lua.VM.Dispatcher ──────────────────────────────────────────
  #
  # The dispatcher reuses these helpers to keep metamethod fidelity in
  # lockstep with the interpreter. Each helper takes operands plus the
  # current `proto` (for source attribution) and returns the same
  # `{value, state}` shape the interpreter clauses produce.
  #
  # Each helper also takes the line of the instruction, so that an error it
  # raises names the same place as the interpreter's.

  @doc false
  @spec dispatcher_binop(atom(), term(), term(), State.t(), term(), term(), term(), non_neg_integer()) ::
          {term(), State.t()}
  def dispatcher_binop(:add, a, b, state, proto, hint_a, hint_b, line) do
    try_binary_metamethod("__add", a, b, state, fn ->
      safe_add(a, b, line, proto.source, hint_a, hint_b, state)
    end)
  end

  def dispatcher_binop(:subtract, a, b, state, proto, hint_a, hint_b, line) do
    try_binary_metamethod("__sub", a, b, state, fn ->
      safe_subtract(a, b, line, proto.source, hint_a, hint_b, state)
    end)
  end

  def dispatcher_binop(:multiply, a, b, state, proto, hint_a, hint_b, line) do
    try_binary_metamethod("__mul", a, b, state, fn ->
      safe_multiply(a, b, line, proto.source, hint_a, hint_b, state)
    end)
  end

  def dispatcher_binop(:divide, a, b, state, proto, hint_a, hint_b, line) do
    try_binary_metamethod("__div", a, b, state, fn ->
      safe_divide(a, b, line, proto.source, hint_a, hint_b, state)
    end)
  end

  def dispatcher_binop(:floor_divide, a, b, state, proto, hint_a, hint_b, line) do
    try_binary_metamethod("__idiv", a, b, state, fn ->
      safe_floor_divide(a, b, line, proto.source, hint_a, hint_b, state)
    end)
  end

  def dispatcher_binop(:modulo, a, b, state, proto, hint_a, hint_b, line) do
    try_binary_metamethod("__mod", a, b, state, fn ->
      safe_modulo(a, b, line, proto.source, hint_a, hint_b, state)
    end)
  end

  def dispatcher_binop(:power, a, b, state, proto, hint_a, hint_b, line) do
    try_binary_metamethod("__pow", a, b, state, fn ->
      safe_power(a, b, line, proto.source, hint_a, hint_b, state)
    end)
  end

  @doc false
  @spec dispatcher_unop(atom(), term(), State.t(), term(), term(), non_neg_integer()) :: {term(), State.t()}
  def dispatcher_unop(:negate, val, state, proto, hint, line) do
    try_unary_metamethod("__unm", val, state, fn -> safe_negate(val, line, proto.source, hint, state) end)
  end

  # Bitwise bridges mirror the `:bitwise_*` / `:shift_*` interpreter clauses
  # (do_execute). The dispatcher inlines the two-integer fast path for band/bor/bxor
  # and bridges here for everything else (non-integers, metamethods) and for
  # all of shl/shr (no profitable inline fast path — shift semantics live in
  # `lua_shift_left` / `lua_shift_right`).
  @doc false
  @spec dispatcher_bitwise(atom(), term(), term(), State.t(), term(), term(), term(), non_neg_integer()) ::
          {term(), State.t()}
  def dispatcher_bitwise(:band, a, b, state, proto, hint_a, hint_b, line) do
    src = proto.source

    try_binary_metamethod("__band", a, b, state, fn ->
      Numeric.to_signed_int64(
        Bitwise.band(to_integer!(a, line, src, hint_a, state), to_integer!(b, line, src, hint_b, state))
      )
    end)
  end

  def dispatcher_bitwise(:bor, a, b, state, proto, hint_a, hint_b, line) do
    src = proto.source

    try_binary_metamethod("__bor", a, b, state, fn ->
      Numeric.to_signed_int64(
        Bitwise.bor(to_integer!(a, line, src, hint_a, state), to_integer!(b, line, src, hint_b, state))
      )
    end)
  end

  def dispatcher_bitwise(:bxor, a, b, state, proto, hint_a, hint_b, line) do
    src = proto.source

    try_binary_metamethod("__bxor", a, b, state, fn ->
      Numeric.to_signed_int64(
        Bitwise.bxor(to_integer!(a, line, src, hint_a, state), to_integer!(b, line, src, hint_b, state))
      )
    end)
  end

  def dispatcher_bitwise(:shl, a, b, state, proto, hint_a, hint_b, line) do
    src = proto.source

    try_binary_metamethod("__shl", a, b, state, fn ->
      lua_shift_left(to_integer!(a, line, src, hint_a, state), to_integer!(b, line, src, hint_b, state))
    end)
  end

  def dispatcher_bitwise(:shr, a, b, state, proto, hint_a, hint_b, line) do
    src = proto.source

    try_binary_metamethod("__shr", a, b, state, fn ->
      lua_shift_right(to_integer!(a, line, src, hint_a, state), to_integer!(b, line, src, hint_b, state))
    end)
  end

  @doc false
  @spec dispatcher_bnot(term(), State.t(), term(), term(), non_neg_integer()) :: {term(), State.t()}
  def dispatcher_bnot(val, state, proto, hint, line) do
    src = proto.source

    try_unary_metamethod("__bnot", val, state, fn ->
      Numeric.to_signed_int64(Bitwise.bnot(to_integer!(val, line, src, hint, state)))
    end)
  end

  @doc false
  @spec dispatcher_cmp(atom(), term(), term(), State.t(), term(), non_neg_integer()) :: {term(), State.t()}
  def dispatcher_cmp(:less_than, a, b, state, proto, line) do
    compare_lt(a, b, state, line, proto.source)
  end

  def dispatcher_cmp(:less_equal, a, b, state, proto, line) do
    compare_le(a, b, state, line, proto.source)
  end

  def dispatcher_cmp(:greater_than, a, b, state, proto, line) do
    # Lua 5.3 §3.4.4: a > b dispatches __lt with swapped operands.
    compare_lt(b, a, state, line, proto.source)
  end

  def dispatcher_cmp(:greater_equal, a, b, state, proto, line) do
    # Lua 5.3 §3.4.4: a >= b is rewritten to b <= a.
    compare_le(b, a, state, line, proto.source)
  end

  def dispatcher_cmp(:equal, a, b, state, _proto, _line) do
    try_equality_metamethod(a, b, state, fn -> lua_equal(a, b) end)
  end

  def dispatcher_cmp(:not_equal, a, b, state, _proto, _line) do
    {eq, new_state} = try_equality_metamethod(a, b, state, fn -> lua_equal(a, b) end)
    {not eq, new_state}
  end

  @doc false
  @spec dispatcher_get_field(term(), term(), State.t(), term(), term(), non_neg_integer()) :: {term(), State.t()}
  def dispatcher_get_field({:tref, id} = tref, name, state, proto, name_hint, line) do
    # Fast path mirrors the interpreter's `:get_field` clause: skip the
    # full `index_value` pipeline when the table has the key and either
    # has no metatable, or the key is present at the data layer.
    table = table_value(state, id)

    case :erlang.map_get(:data, table) do
      %{^name => value} ->
        {value, state}

      _ ->
        case :erlang.map_get(:metatable, table) do
          nil -> {nil, state}
          _ -> index_value(tref, name, state, line, proto.source, name_hint)
        end
    end
  end

  def dispatcher_get_field(value, name, state, proto, name_hint, line) do
    index_value(value, name, state, line, proto.source, name_hint)
  end

  # ── Dispatcher bridges: table opcodes ───────────────────────────────────
  #
  # These wrap the same `defp` helpers that the interpreter's `:get_table`
  # / `:set_table` / `:set_field` / `:length` clauses call, so the
  # dispatcher inherits metamethod fidelity for free.

  @doc false
  @spec dispatcher_get_table(term(), term(), State.t(), term(), term(), non_neg_integer()) ::
          {term(), State.t()}
  def dispatcher_get_table(value, key, state, proto, name_hint, line) do
    index_value(value, key, state, line, proto.source, name_hint)
  end

  @doc false
  @spec dispatcher_set_table(term(), term(), term(), State.t(), term(), term(), non_neg_integer()) ::
          State.t() | no_return()
  def dispatcher_set_table({:tref, _} = tref, key, value, state, proto, _name_hint, line) do
    newindex_at(tref, key, value, state, line, proto.source)
  end

  def dispatcher_set_table(value, _key, _value, state, proto, name_hint, line) do
    raise_index_type_error(value, line, proto.source, name_hint, state)
  end

  # A write to a table with no metatable runs no Lua code and makes nothing,
  # so the caller needs no collection check after it.
  @doc false
  @spec dispatcher_raw_set(Table.t(), pos_integer(), term(), term(), State.t(), term(), non_neg_integer()) ::
          State.t() | no_return()
  def dispatcher_raw_set(_table, _id, key, _value, state, proto, line) when key == nil or key == :nan do
    raise RuntimeError,
      value: bad_key_message(key),
      line: line,
      source: proto.source,
      position: Position.at(line, proto.source),
      state: state
  end

  def dispatcher_raw_set(table, id, key, value, state, _proto, _line) do
    store_table(state, id, Table.put(table, key, value))
  end

  @doc false
  @spec dispatcher_set_field(term(), binary(), term(), State.t(), term(), term(), non_neg_integer()) ::
          State.t() | no_return()
  def dispatcher_set_field({:tref, _} = tref, name, value, state, proto, _name_hint, line) do
    newindex_at(tref, name, value, state, line, proto.source)
  end

  def dispatcher_set_field(value, _name, _value, state, proto, name_hint, line) do
    raise_index_type_error(value, line, proto.source, name_hint, state)
  end

  @doc false
  @spec dispatcher_length(term(), State.t(), term(), non_neg_integer()) :: {term(), State.t()}
  def dispatcher_length(value, state, _proto, _line) when is_binary(value), do: {byte_size(value), state}

  def dispatcher_length(value, state, proto, line) do
    try_unary_metamethod("__len", value, state, fn ->
      case value do
        {:tref, id} ->
          table = table_value(state, id)
          Table.length(table)

        v when is_list(v) ->
          length(v)

        _ ->
          raise_length_type_error(value, line, proto.source, state)
      end
    end)
  end

  # Lua 5.3 §3.4.7: `#` is defined for strings and tables only; any other
  # operand without a `__len` metamethod is a type error, never 0.
  defp raise_length_type_error(value, line, source, state) do
    raise TypeError,
      value: "attempt to get length of a #{Value.type_name(value)} value",
      line: line,
      source: source,
      error_kind: :length_non_table,
      value_type: value_type(value),
      state: state
  end

  @doc false
  @spec dispatcher_coerce_numeric_for_controls(term(), term(), term(), State.t(), term(), non_neg_integer()) ::
          {Lua.lua_number(), Lua.lua_number(), Lua.lua_number()}
  def dispatcher_coerce_numeric_for_controls(init, limit, step, state, proto, line) do
    coerce_numeric_for_controls(init, limit, step, state, line, proto.source)
  end

  # ── Dispatcher bridges: B5c-v2 ──────────────────────────────────────────
  #
  # `:self` method resolution. Wraps `index_value/6` so __index metamethod
  # dispatch matches the interpreter clause-for-clause.
  @doc false
  @spec dispatcher_index_method_target(term(), term(), State.t(), term(), term(), non_neg_integer()) ::
          {term(), State.t()}
  def dispatcher_index_method_target(obj, method_name, state, proto, name_hint, line) do
    index_value(obj, method_name, state, line, proto.source, name_hint)
  end

  # `:generic_for` step: invoke the iterator function. The iterator can be
  # any callable value (Lua closure, compiled closure, native function,
  # value with `__call`), so we route through `call_value/5` which handles
  # the whole shape via the interpreter's call machinery. `line` is the
  # source line baked into the `:generic_for` opcode so a native iterator
  # that raises mid-iteration (e.g. `error()`) attributes to the `for`
  # statement rather than leaking `:0:`.
  @doc false
  @spec dispatcher_call_value(term(), [term()], term(), State.t(), non_neg_integer()) ::
          {[term()], State.t()}
  def dispatcher_call_value(callable, args, proto, state, line) do
    call_value(callable, args, proto, state, line)
  end

  # The text of a number operand of `..`, for the dispatcher.
  @doc false
  @spec dispatcher_number_text(term()) :: binary()
  def dispatcher_number_text(value) when is_lua_number(value), do: concat_coerce(value, nil, nil, nil)
  def dispatcher_number_text(value) when is_binary(value), do: value

  # `:concatenate` with an operand which is neither a string nor a number, so
  # one that consults `__concat`.
  @doc false
  @spec dispatcher_concat(term(), term(), State.t(), term(), non_neg_integer()) :: {term(), State.t()}
  def dispatcher_concat(left, right, state, proto, line) do
    src = proto.source

    try_binary_metamethod("__concat", left, right, state, fn ->
      concat_checked(concat_coerce(left, line, src, state), concat_coerce(right, line, src, state), state, line, src)
    end)
  end

  # `:call_*` out-of-mode bridge with name_hint-aware error wording.
  # The plain `call_function/3` path doesn't take a hint, so calling a
  # nil/non-function with `(upvalue 'x')`-style attribution would drop
  # the suffix. This wraps the same dispatch as `call_function/3` for
  # the callable shapes and inlines the type-error paths so the
  # dispatcher's error messages match the interpreter's `:call` opcode.
  @doc false
  @spec dispatcher_call_function(term(), [term()], State.t(), term(), term(), non_neg_integer()) ::
          {[term()], State.t()}
  def dispatcher_call_function(nil, _args, state, proto, name_hint, line) do
    raise TypeError,
      value: "attempt to call a nil value" <> format_target_hint(name_hint),
      source: proto.source,
      call_stack: state.call_stack,
      line: line,
      error_kind: :call_nil,
      value_type: nil,
      state: state
  end

  def dispatcher_call_function({:lua_closure, _, _} = closure, args, state, _proto, _name_hint, _line),
    do: call_function(closure, args, state)

  def dispatcher_call_function({:compiled_closure, _, _} = closure, args, state, _proto, _name_hint, _line),
    do: call_function(closure, args, state)

  def dispatcher_call_function({:native_func, _} = nf, args, state, proto, _name_hint, line) do
    # Publish the source line baked into the call opcode by the encoder so
    # raise sites reading `current_position/0` — `error()`'s §6.1 prefix,
    # stdlib bad-argument raises — attribute to the right call site.
    #
    # Every compiled-mode stdlib call lands here, so the bridge talks to the
    # process dictionary through the BIFs instead of the `Process.*`
    # wrappers. The restore must run on raise too — not every entry into
    # this bridge sits under `execute/5`'s `after restore_position/1` net
    # (e.g. `Lua.call_function/3` invoking a compiled closure), so a
    # raise-skipped restore would leak a stale position into later,
    # unrelated evaluations' diagnostics.
    prev_pos = :erlang.get(@position_key)
    :erlang.put(@position_key, {line, proto.source})

    # Matches the interpreter: a direct native call from Lua is not charged.
    # Only an error waiting for a line is caught, so that one which has its
    # place, as `error` gives its own, is not raised a second time.
    try do
      call_function_uncharged(nf, args, state)
    catch
      :error, %{position: waiting} = e when waiting in [:caller, :operator] ->
        :erlang.raise(:error, Position.place(e, line, proto.source), __STACKTRACE__)
    after
      case prev_pos do
        :undefined -> :erlang.erase(@position_key)
        pos -> :erlang.put(@position_key, pos)
      end
    end
  end

  def dispatcher_call_function(other, args, state, proto, name_hint, line) do
    case lookup_metamethod(other, "__call", state) do
      nil ->
        raise TypeError,
          value: "attempt to call a #{Value.type_name(other)} value" <> format_target_hint(name_hint),
          source: proto.source,
          call_stack: state.call_stack,
          line: line,
          error_kind: :call_non_function,
          value_type: value_type(other),
          state: state

      call_mm ->
        call_metamethod_of_call(call_mm, [other | args], state, proto, line)
    end
  end

  # Every Lua call pushes one call frame, so the runtime shape is a flat
  # 3-tuple `{source, line, name_hint}` carrying the raw `name_hint` tag;
  # the `hint_name` / `hint_namewhat` decoding is deferred to the cold
  # readers (`frame_name/1`, `frame_namewhat/1`) that only run during
  # traceback formatting and `debug.getinfo`. A tuple is ~4 words against
  # ~7 for a 4-key map, and skips two function calls per frame.
  @typedoc false
  @type call_frame() :: {term(), non_neg_integer(), term()} | map()

  # Frame accessors decode either the runtime's flat 3-tuple
  # `{source, line, name_hint}` or a caller-supplied map frame
  # (`%{source:, line:, name:}` — accepted by the public `ErrorFormatter`
  # entry points and used in tests). Map frames already carry decoded
  # `:name`/`:namewhat`, so there is no hint to expand.

  @doc false
  @spec frame_source(call_frame()) :: term()
  def frame_source({source, _line, _hint}), do: source
  def frame_source(frame) when is_map(frame), do: Map.get(frame, :source)

  @doc false
  @spec frame_line(call_frame()) :: non_neg_integer() | nil
  def frame_line({_source, line, _hint}), do: line
  def frame_line(frame) when is_map(frame), do: Map.get(frame, :line)

  @doc false
  @spec frame_name(call_frame()) :: String.t() | nil
  def frame_name({_source, _line, hint}), do: hint_name(hint)
  def frame_name(frame) when is_map(frame), do: Map.get(frame, :name)

  @doc false
  @spec frame_namewhat(call_frame()) :: String.t()
  def frame_namewhat({_source, _line, hint}), do: hint_namewhat(hint)
  def frame_namewhat(frame) when is_map(frame), do: Map.get(frame, :namewhat, "")

  # ── Break ──────────────────────────────────────────────────────────────────

  defp do_execute([:break | _rest], regs, upvalues, proto, state, cont, frames, line, instruction_count) do
    {exit_is, rest_cont} = find_loop_exit(cont)
    do_execute(exit_is, regs, upvalues, proto, state, rest_cont, frames, line, instruction_count)
  end

  # ── Goto ───────────────────────────────────────────────────────────────────
  #
  # `Lua.Compiler.GotoResolution` rewrote each `goto` to `{:goto, id}` and
  # recorded `proto.goto_targets[id] = {depth, level, target_tail, direction}`.
  # Dropping `depth` `cont` entries leaves the blocks between here and the
  # target; `target_tail` is the destination block's instruction suffix after
  # the `::label::`.

  defp do_execute([{:goto, id} | _rest], regs, upvalues, proto, state, cont, frames, line, instruction_count) do
    case proto.goto_targets do
      %{^id => {depth, level, target_tail, direction}} ->
        {state, instruction_count} = charge_goto(direction, state, instruction_count)
        # Close upvalue cells for locals allocated beyond the target's scope:
        # the blocks the goto leaves (or re-enters, on a backward jump) take
        # their captured locals with them, so the next pass through gets fresh
        # cells — matching Lua 5.3 §3.3.4 block-exit semantics.
        state = close_open_upvalues_at_or_above(state, level)
        do_execute(target_tail, regs, upvalues, proto, state, Enum.drop(cont, depth), frames, line, instruction_count)

      _ ->
        raise InternalError, value: "goto target not found"
    end
  end

  # ── Label ──────────────────────────────────────────────────────────────────

  defp do_execute(
         [{:label, _name, _level, _block_path} | rest],
         regs,
         upvalues,
         proto,
         state,
         cont,
         frames,
         line,
         instruction_count
       ) do
    do_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)
  end

  # ── Instructions exhausted — handle continuations and frames ───────────────

  defp do_execute([], regs, upvalues, proto, state, cont, frames, line, instruction_count) do
    case cont do
      # Normal instruction continuation
      [next_is | rest_cont] when is_list(next_is) ->
        do_execute(next_is, regs, upvalues, proto, state, rest_cont, frames, line, instruction_count)

      # Fell off end of a loop body normally — consume the loop_exit marker
      [{:loop_exit, _} | rest_cont] ->
        do_execute([], regs, upvalues, proto, state, rest_cont, frames, line, instruction_count)

      # After while condition body — check test_reg; enter body or exit loop
      [{:cps_while_test, test_reg, loop_body, cond_body, rest, outer_cont} | _] ->
        loop_exit_cont = [{:loop_exit, rest} | outer_cont]

        if Value.truthy?(elem(regs, test_reg)) do
          body_done = {:cps_while_body, test_reg, loop_body, cond_body, rest, outer_cont}

          do_execute(
            loop_body,
            regs,
            upvalues,
            proto,
            state,
            [body_done | loop_exit_cont],
            frames,
            line,
            instruction_count
          )
        else
          do_execute(rest, regs, upvalues, proto, state, outer_cont, frames, line, instruction_count)
        end

      # After while loop body — restart condition
      [{:cps_while_body, test_reg, loop_body, cond_body, rest, outer_cont} | _] ->
        {state, instruction_count} = tick(state, instruction_count)
        loop_exit_cont = [{:loop_exit, rest} | outer_cont]
        cond_check = {:cps_while_test, test_reg, loop_body, cond_body, rest, outer_cont}

        do_execute(
          cond_body,
          regs,
          upvalues,
          proto,
          state,
          [cond_check | loop_exit_cont],
          frames,
          line,
          instruction_count
        )

      # After repeat body — execute condition
      [{:cps_repeat_body, loop_body, cond_body, test_reg, rest, outer_cont} | _] ->
        loop_exit_cont = [{:loop_exit, rest} | outer_cont]
        cond_check = {:cps_repeat_cond, loop_body, cond_body, test_reg, rest, outer_cont}

        do_execute(
          cond_body,
          regs,
          upvalues,
          proto,
          state,
          [cond_check | loop_exit_cont],
          frames,
          line,
          instruction_count
        )

      # After repeat condition — check test_reg; exit or repeat
      [{:cps_repeat_cond, loop_body, cond_body, test_reg, rest, outer_cont} | _] ->
        if Value.truthy?(elem(regs, test_reg)) do
          # Condition true = exit loop (repeat UNTIL)
          do_execute(rest, regs, upvalues, proto, state, outer_cont, frames, line, instruction_count)
        else
          # Condition false = repeat body
          {state, instruction_count} = tick(state, instruction_count)
          loop_exit_cont = [{:loop_exit, rest} | outer_cont]
          body_done = {:cps_repeat_body, loop_body, cond_body, test_reg, rest, outer_cont}

          do_execute(
            loop_body,
            regs,
            upvalues,
            proto,
            state,
            [body_done | loop_exit_cont],
            frames,
            line,
            instruction_count
          )
        end

      # After numeric_for body — increment counter and re-check
      [{:cps_numeric_for, base, loop_var, body, rest, outer_cont} | _] ->
        counter = elem(regs, base)
        step = elem(regs, base + 2)
        # A float counter that steps past the float range becomes an infinity.
        new_counter =
          try do
            counter + step
          rescue
            ArithmeticError -> Special.add(counter, step)
          end

        regs = put_elem(regs, base, new_counter)
        limit = elem(regs, base + 1)

        should_continue =
          cond do
            not (is_number(new_counter) and is_number(limit) and is_number(step)) ->
              Special.for_continue?(new_counter, limit, step)

            step > 0 ->
              new_counter <= limit

            true ->
              new_counter >= limit
          end

        if should_continue do
          {state, instruction_count} = tick(state, instruction_count)
          regs = put_elem(regs, loop_var, new_counter)

          state = close_open_upvalues_at_or_above(state, loop_var)

          loop_exit_cont = [{:loop_exit, rest} | outer_cont]
          body_done = {:cps_numeric_for, base, loop_var, body, rest, outer_cont}
          do_execute(body, regs, upvalues, proto, state, [body_done | loop_exit_cont], frames, line, instruction_count)
        else
          # The last pass may have left a charge for the tick that did not come.
          state = stamp_tally(state, instruction_count)
          do_execute(rest, regs, upvalues, proto, state, outer_cont, frames, line, instruction_count)
        end

      # After generic_for body — call iterator and re-check
      [{:cps_generic_for, base, var_regs, body, rest, outer_cont, for_line} | _] ->
        iter_func = elem(regs, base)
        invariant_state = elem(regs, base + 1)
        control = elem(regs, base + 2)

        state = stamp_tally(state, instruction_count)
        # The body moved `line` on. The call of the iterator, and what an error
        # in it names, belong to the line of the `for`.
        {results, state} = call_value(iter_func, [invariant_state, control], proto, state, for_line)
        instruction_count = state.instruction_count
        first_result = List.first(results)

        if first_result == nil do
          check_execute(rest, regs, upvalues, proto, state, outer_cont, frames, for_line, instruction_count)
        else
          {state, instruction_count} = tick(state, instruction_count)
          regs = put_elem(regs, base + 2, first_result)

          regs =
            var_regs
            |> Enum.with_index()
            |> Enum.reduce(regs, fn {var_reg, i}, r -> put_elem(r, var_reg, Enum.at(results, i)) end)

          first_var_reg = List.first(var_regs)
          state = close_open_upvalues_at_or_above(state, first_var_reg)
          state = gc(state, regs, frames)

          loop_exit_cont = [{:loop_exit, rest} | outer_cont]
          body_done = {:cps_generic_for, base, var_regs, body, rest, outer_cont, for_line}

          do_execute(
            body,
            regs,
            upvalues,
            proto,
            state,
            [body_done | loop_exit_cont],
            frames,
            for_line,
            instruction_count
          )
        end

      # Continuation stack exhausted — check frames for pending function return
      [] ->
        case frames do
          pin when is_integer(pin) ->
            {[], regs, finish_instructions(state, instruction_count)}

          [frame | rest_frames] ->
            do_frame_return([], regs, state, frame, rest_frames, line, instruction_count)
        end
    end
  end

  # ── load_constant ──────────────────────────────────────────────────────────

  defp do_execute(
         [{:load_constant, dest, value} | rest],
         regs,
         upvalues,
         proto,
         state,
         cont,
         frames,
         line,
         instruction_count
       ) do
    regs = put_elem(regs, dest, value)
    do_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)
  end

  # ── load_boolean ───────────────────────────────────────────────────────────

  defp do_execute(
         [{:load_boolean, dest, value} | rest],
         regs,
         upvalues,
         proto,
         state,
         cont,
         frames,
         line,
         instruction_count
       ) do
    regs = put_elem(regs, dest, value)
    do_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)
  end

  # ── get_global ─────────────────────────────────────────────────────────────

  defp do_execute([{:get_global, dest, name} | rest], regs, upvalues, proto, state, cont, frames, line, instruction_count) do
    value = State.get_global(state, name)
    regs = put_elem(regs, dest, value)
    do_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)
  end

  # ── load_env ───────────────────────────────────────────────────────────────
  # Loads the chunk's `_ENV` table reference into `dest`. Plan A16 emits this
  # at the start of every chunk so `_ENV` (a chunk-level local at register 0)
  # is initialised before user code runs. A chunk loaded with a custom
  # environment carries it in upvalue slot 0 (see `Stdlib.compile_loaded_chunk`);
  # otherwise `_ENV` defaults to the global table `_G`.

  defp do_execute([{:load_env, dest} | rest], regs, upvalues, proto, state, cont, frames, line, instruction_count) do
    regs = put_elem(regs, dest, load_env_value(upvalues, state))
    do_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)
  end

  # ── get_upvalue / set_upvalue ──────────────────────────────────────────────
  #
  # The closure's `upvalues` tuple holds the cell ref directly, so resolving a
  # depth-N upvalue is already a constant-time `elem/2` read — there is no
  # frame-list walk to short-circuit the way luerl's `get_env_var_1/4`
  # (`luerl_emul.erl`) skips `lists:nth/2` for depth 1 and 2.
  #
  # The upvalue *value* cannot be inlined into the tuple. The tuple is captured
  # by value into the (immutable) closure term, while the value is mutable
  # shared state: a later `set_upvalue` (or `set_open_upvalue`, or
  # `debug.setupvalue`) must be visible to the next call of this closure and to
  # any sibling closure that captured the same parent local. That shared,
  # call-to-call-persistent store is `state.upvalue_cells`, keyed by the cell
  # ref and threaded through `State`; the compiled dispatcher (`Lua.VM.Dispatcher`),
  # `_ENV` rebinding, and `debug.getupvalue`/`setupvalue` all read and write the
  # same cell. `Map.get/2` keeps the nil-for-dangling-cell semantics the
  # dispatcher mirrors.

  defp do_execute(
         [{:get_upvalue, dest, index} | rest],
         regs,
         upvalues,
         proto,
         state,
         cont,
         frames,
         line,
         instruction_count
       ) do
    cell_ref = elem(upvalues, index)
    value = cell_value(state, cell_ref)
    regs = put_elem(regs, dest, value)
    do_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)
  end

  # ── set_upvalue ────────────────────────────────────────────────────────────

  defp do_execute(
         [{:set_upvalue, index, source} | rest],
         regs,
         upvalues,
         proto,
         state,
         cont,
         frames,
         line,
         instruction_count
       ) do
    cell_ref = elem(upvalues, index)
    value = elem(regs, source)
    state = %{state | upvalue_cells: Map.put(state.upvalue_cells, cell_ref, value)}
    do_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)
  end

  # ── get_open_upvalue ───────────────────────────────────────────────────────

  # Read a captured-local value, preferring the upvalue cell when one exists.
  # If no cell has been created yet (no closure has captured this register),
  # the register itself is the source of truth -- the next closure that
  # captures the register will create a cell from the current register value.
  defp do_execute(
         [{:get_open_upvalue, dest, reg} | rest],
         regs,
         upvalues,
         proto,
         state,
         cont,
         frames,
         line,
         instruction_count
       ) do
    value =
      case :maps.get(reg, state.open_upvalues, nil) do
        nil -> elem(regs, reg)
        cell_ref -> cell_value(state, cell_ref)
      end

    regs = put_elem(regs, dest, value)
    do_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)
  end

  # ── close_upvalues ─────────────────────────────────────────────────────────
  #
  # Emitted at the end of a block scope (e.g. `do…end`) whose locals could
  # have been captured by a closure created inside the block. Per Lua 5.3
  # §3.4.10, those upvalue cells must be detached from the register as the
  # locals go out of scope so the next statement reusing those register
  # slots does not read or overwrite the stale cell. Loop bodies do this on
  # each iteration boundary in the continuation handlers above; this is the
  # same operation for non-loop block exits.
  defp do_execute(
         [{:close_upvalues, threshold} | rest],
         regs,
         upvalues,
         proto,
         state,
         cont,
         frames,
         line,
         instruction_count
       ) do
    state = close_open_upvalues_at_or_above(state, threshold)
    do_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)
  end

  # ── set_open_upvalue ───────────────────────────────────────────────────────

  # Write a captured-local value through the upvalue cell when one exists.
  # If no cell has been created yet, this is a no-op: the register already
  # holds the value (codegen always emits a move into the register before
  # set_open_upvalue), and the next closure that captures the register will
  # create a cell from the current register value.
  defp do_execute(
         [{:set_open_upvalue, reg, source} | rest],
         regs,
         upvalues,
         proto,
         state,
         cont,
         frames,
         line,
         instruction_count
       ) do
    state =
      case :maps.get(reg, state.open_upvalues, nil) do
        nil ->
          state

        cell_ref ->
          value = elem(regs, source)
          %{state | upvalue_cells: Map.put(state.upvalue_cells, cell_ref, value)}
      end

    do_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)
  end

  # ── source_line — Target A: update line param only, no State struct copy ───

  defp do_execute(
         [{:source_line, new_line, _file} | rest],
         regs,
         upvalues,
         proto,
         state,
         cont,
         frames,
         _line,
         instruction_count
       ) do
    do_execute(rest, regs, upvalues, proto, state, cont, frames, new_line, instruction_count)
  end

  # ── move ───────────────────────────────────────────────────────────────────

  defp do_execute([{:move, dest, source} | rest], regs, upvalues, proto, state, cont, frames, line, instruction_count) do
    value = elem(regs, source)
    regs = put_elem(regs, dest, value)
    do_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)
  end

  # ── test — push rest as continuation, tail-call body ──────────────────────

  defp do_execute(
         [{:test, reg, then_body, else_body} | rest],
         regs,
         upvalues,
         proto,
         state,
         cont,
         frames,
         line,
         instruction_count
       ) do
    body = if Value.truthy?(elem(regs, reg)), do: then_body, else: else_body
    do_execute(body, regs, upvalues, proto, state, [rest | cont], frames, line, instruction_count)
  end

  # ── test_and — short-circuit AND, push rest as continuation ───────────────

  defp do_execute(
         [{:test_and, dest, source, rest_body} | rest],
         regs,
         upvalues,
         proto,
         state,
         cont,
         frames,
         line,
         instruction_count
       ) do
    value = elem(regs, source)

    if Value.truthy?(value) do
      do_execute(rest_body, regs, upvalues, proto, state, [rest | cont], frames, line, instruction_count)
    else
      regs = put_elem(regs, dest, value)
      do_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)
    end
  end

  # ── test_or — short-circuit OR, push rest as continuation ─────────────────

  defp do_execute(
         [{:test_or, dest, source, rest_body} | rest],
         regs,
         upvalues,
         proto,
         state,
         cont,
         frames,
         line,
         instruction_count
       ) do
    value = elem(regs, source)

    if Value.truthy?(value) do
      regs = put_elem(regs, dest, value)
      do_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)
    else
      do_execute(rest_body, regs, upvalues, proto, state, [rest | cont], frames, line, instruction_count)
    end
  end

  # ── while_loop — CPS: condition → check → body → restart ─────────────────

  defp do_execute(
         [{:while_loop, cond_body, test_reg, loop_body} | rest],
         regs,
         upvalues,
         proto,
         state,
         cont,
         frames,
         line,
         instruction_count
       ) do
    loop_exit_cont = [{:loop_exit, rest} | cont]
    cond_check = {:cps_while_test, test_reg, loop_body, cond_body, rest, cont}
    do_execute(cond_body, regs, upvalues, proto, state, [cond_check | loop_exit_cont], frames, line, instruction_count)
  end

  # ── repeat_loop — CPS: body → condition → check → restart ────────────────

  defp do_execute(
         [{:repeat_loop, loop_body, cond_body, test_reg} | rest],
         regs,
         upvalues,
         proto,
         state,
         cont,
         frames,
         line,
         instruction_count
       ) do
    loop_exit_cont = [{:loop_exit, rest} | cont]
    body_done = {:cps_repeat_body, loop_body, cond_body, test_reg, rest, cont}
    do_execute(loop_body, regs, upvalues, proto, state, [body_done | loop_exit_cont], frames, line, instruction_count)
  end

  # ── numeric_for — CPS ─────────────────────────────────────────────────────

  defp do_execute(
         [{:numeric_for, base, loop_var, body} | rest],
         regs,
         upvalues,
         proto,
         state,
         cont,
         frames,
         line,
         instruction_count
       ) do
    # Lua 5.3 §3.3.5: the three control values are coerced to numbers using
    # the same rules as arithmetic operators. If both initial value and step
    # are integers (after coercion), the loop is done with integers; if
    # either is a float, all three are promoted to floats. Coerce once at
    # loop start and write the canonical numbers back into the control
    # registers so subsequent iterations work on numbers.
    {counter, limit, step} =
      coerce_numeric_for_controls(
        elem(regs, base),
        elem(regs, base + 1),
        elem(regs, base + 2),
        state,
        line,
        proto.source
      )

    regs =
      regs
      |> put_elem(base, counter)
      |> put_elem(base + 1, limit)
      |> put_elem(base + 2, step)

    should_continue =
      cond do
        not (is_number(counter) and is_number(limit) and is_number(step)) -> Special.for_start?(counter, limit, step)
        step > 0 -> counter <= limit
        true -> counter >= limit
      end

    if should_continue do
      regs = put_elem(regs, loop_var, counter)

      state = close_open_upvalues_at_or_above(state, loop_var)

      loop_exit_cont = [{:loop_exit, rest} | cont]
      body_done = {:cps_numeric_for, base, loop_var, body, rest, cont}
      do_execute(body, regs, upvalues, proto, state, [body_done | loop_exit_cont], frames, line, instruction_count)
    else
      do_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)
    end
  end

  # ── generic_for — CPS ─────────────────────────────────────────────────────

  defp do_execute(
         [{:generic_for, base, var_regs, body} | rest],
         regs,
         upvalues,
         proto,
         state,
         cont,
         frames,
         line,
         instruction_count
       ) do
    iter_func = elem(regs, base)
    invariant_state = elem(regs, base + 1)
    control = elem(regs, base + 2)

    state = stamp_tally(state, instruction_count)
    {results, state} = call_value(iter_func, [invariant_state, control], proto, state, line)
    instruction_count = state.instruction_count
    first_result = List.first(results)

    if first_result == nil do
      check_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)
    else
      regs = put_elem(regs, base + 2, first_result)

      regs =
        var_regs
        |> Enum.with_index()
        |> Enum.reduce(regs, fn {var_reg, i}, r ->
          put_elem(r, var_reg, Enum.at(results, i))
        end)

      first_var_reg = List.first(var_regs)
      state = close_open_upvalues_at_or_above(state, first_var_reg)
      state = gc(state, regs, frames)

      loop_exit_cont = [{:loop_exit, rest} | cont]
      body_done = {:cps_generic_for, base, var_regs, body, rest, cont, line}
      do_execute(body, regs, upvalues, proto, state, [body_done | loop_exit_cont], frames, line, instruction_count)
    end
  end

  # ── closure ────────────────────────────────────────────────────────────────

  defp do_execute(
         [{:closure, dest, proto_index} | rest],
         regs,
         upvalues,
         proto,
         state,
         cont,
         frames,
         line,
         instruction_count
       ) do
    nested_proto = Enum.at(proto.prototypes, proto_index)

    {captured_upvalues_reversed, state} =
      Enum.reduce(nested_proto.upvalue_descriptors, {[], state}, fn
        {:parent_local, reg, _name}, {cells, state} ->
          case :maps.get(reg, state.open_upvalues, nil) do
            nil ->
              number = state.next_id
              cell_ref = State.cell_id(number)
              value = elem(regs, reg)

              state = %{
                state
                | upvalue_cells: Map.put(state.upvalue_cells, cell_ref, value),
                  open_upvalues: Map.put(state.open_upvalues, reg, cell_ref),
                  next_id: number + 1
              }

              {[cell_ref | cells], state}

            existing_cell ->
              {[existing_cell | cells], state}
          end

        {:parent_upvalue, index, _name}, {cells, state} ->
          {[elem(upvalues, index) | cells], state}
      end)

    captured_upvalues = Enum.reverse(captured_upvalues_reversed)
    upvalues_tuple = List.to_tuple(captured_upvalues)

    # Sub-prototypes are compiled to bytecode independently. The closure
    # value tag reflects which executor path will run the function — the
    # decision flows through the closure tag rather than back through the
    # parent prototype, so a compiled child can be called from an
    # interpreted parent and vice versa.
    closure =
      case nested_proto.bytecode do
        nil -> {:lua_closure, nested_proto, upvalues_tuple}
        _ -> {:compiled_closure, nested_proto, upvalues_tuple}
      end

    regs = put_elem(regs, dest, closure)
    check_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)
  end

  # ── call_self — a call whose callee is the running prototype ───────────────
  #
  # `Lua.Compiler.Peephole` emits this for a `local function` it has proved
  # is permanently bound to itself, dropping the `get_upvalue` that used to
  # load the closure into the callee register. The dispatcher recurses
  # without materialising a closure at all; the interpreter has no such
  # short cut to take, so it reconstructs the value the upvalue cell holds —
  # this prototype closed over these upvalues — and runs an ordinary call.
  # Identical work, identical results, identical errors.
  defp do_execute(
         [{:call_self, base, arg_count, result_count, name_hint} | rest],
         regs,
         upvalues,
         proto,
         state,
         cont,
         frames,
         line,
         instruction_count
       ) do
    tag = if proto.bytecode, do: :compiled_closure, else: :lua_closure
    regs = put_elem(regs, base, {tag, proto, upvalues})

    do_execute(
      [{:call, base, arg_count, result_count, name_hint} | rest],
      regs,
      upvalues,
      proto,
      state,
      cont,
      frames,
      line,
      instruction_count
    )
  end

  # ── call — Lua closures via CPS frames; native functions inline ────────────

  defp do_execute(
         [{:call, base, arg_count, result_count, name_hint} | rest],
         regs,
         upvalues,
         proto,
         state,
         cont,
         frames,
         line,
         instruction_count
       ) do
    func_value = elem(regs, base)

    # Resolve the number of args without materializing a list. Negative arg
    # counts and `{:multi, _}` both fold in `state.multi_return_count`. For
    # the Lua-closure path we can copy directly from caller regs into the
    # callee's freshly-built register tuple; building the intermediate args
    # list (which fib calls 100k+ times) was a major source of allocation
    # churn (Range/with_index/reduce/take/slice/at in the profile).
    total_args =
      case arg_count do
        {:multi, fixed_count} -> fixed_count + state.multi_return_count
        n when is_integer(n) and n > 0 -> n
        n when is_integer(n) and n < 0 -> -(n + 1) + state.multi_return_count
        0 -> 0
      end

    case func_value do
      {:compiled_closure, callee_proto, callee_upvalues} ->
        # Shortcut for interpreter → dispatcher hand-off: materialize the
        # args list and route through `Dispatcher.execute/4`, which mirrors
        # the semantics of the `:lua_closure` clause below (param/vararg
        # setup, open-upvalue save/restore). The dispatcher's own
        # `:call_one` clause handles dispatcher → dispatcher chains
        # without going through this branch.
        args = collect_args(regs, base + 1, total_args)
        call_info = {proto.source, line, name_hint}
        instruction_count = tick_call(state, instruction_count)
        check_call_depth(state, instruction_count)
        # Carry the tally into the dispatcher so the budget spans the
        # boundary; `Dispatcher.execute/4` seeds from `state.instruction_count` and
        # writes its final tally back there.
        state = %{
          state
          | call_stack: [call_info | state.call_stack],
            call_depth: state.call_depth + 1,
            instruction_count: instruction_count
        }

        {results, state} = Dispatcher.execute(callee_proto, args, callee_upvalues, state)
        instruction_count = state.instruction_count
        state = %{state | call_stack: tl(state.call_stack), call_depth: state.call_depth - 1}

        continue_after_call(
          results,
          regs,
          rest,
          upvalues,
          proto,
          state,
          cont,
          frames,
          line,
          instruction_count,
          base,
          result_count
        )

      {:lua_closure, callee_proto, callee_upvalues} ->
        param_count = callee_proto.param_count

        # No +N buffer: codegen reports the honest peak register, and the
        # only opcodes that can write past it (multi-return result write-back
        # in `do_frame_return`/`continue_after_call`, unbounded `:vararg`)
        # grow the tuple lazily via `ensure_regs_capacity/2`. This mirrors
        # the dispatcher's `init_regs/2`, which has always run with no buffer.
        callee_regs =
          Tuple.duplicate(nil, max(callee_proto.max_registers, param_count))

        # Copy directly from caller regs[base+1..] into callee regs[0..param_count-1].
        # Fast path for the common 0/1/2-arg cases avoids the loop overhead.
        callee_regs = copy_args_to_regs(regs, base + 1, callee_regs, 0, min(total_args, param_count))

        callee_proto =
          if callee_proto.is_vararg do
            vararg_count = max(total_args - param_count, 0)
            varargs = collect_args(regs, base + 1 + param_count, vararg_count)
            %{callee_proto | varargs: varargs}
          else
            callee_proto
          end

        frame = %{
          rest: rest,
          cont: cont,
          regs: regs,
          upvalues: upvalues,
          proto: proto,
          base: base,
          result_count: result_count,
          open_upvalues: state.open_upvalues
        }

        call_info = {proto.source, line, name_hint}

        instruction_count = tick_call(state, instruction_count)
        check_call_depth(state, instruction_count)

        state = %{
          state
          | call_stack: [call_info | state.call_stack],
            call_depth: state.call_depth + 1,
            open_upvalues: %{},
            instruction_count: instruction_count
        }

        # Tail call — Erlang stack does not grow
        do_execute(
          callee_proto.instructions,
          callee_regs,
          callee_upvalues,
          callee_proto,
          state,
          [],
          [frame | frames],
          line,
          instruction_count
        )

      {:native_func, fun} ->
        # Native callbacks still consume args as a list — materialize it here.
        args = collect_args(regs, base + 1, total_args)

        # Stash the calling Lua position in the process dict so the native
        # callback can read it via `current_position/0` if it raises (e.g.
        # `assert`, `error`, stdlib type checks). The values are restored
        # after the call so nested native invocations don't leak. Doing
        # this only at the native boundary — instead of on every
        # `:source_line` opcode — keeps the success path fast.
        prev_pos = Process.get(@position_key, @unset)
        set_position(line, proto.source)

        # Carry the tally into the native callback so a callback that
        # re-enters Lua (pcall, a sort comparator, a gsub function) keeps
        # accumulating against the same budget instead of restarting it.
        state = stamp_tally(state, instruction_count)

        {results, state} =
          try do
            # Inside the `try`: a passed deadline must restore the position too.
            case fun.(args, check_deadline(state)) do
              {r, %State{} = s} when is_list(r) ->
                {r, s}

              {r, %State{} = s} ->
                {List.wrap(r), s}

              other ->
                raise InternalError,
                  value: "native function returned invalid result: #{inspect(other)}, expected {results, state}"
            end
          rescue
            e -> reraise annotate_frame_state(Position.place(e, line, proto.source), state), __STACKTRACE__
          after
            restore_position(prev_pos)
          end

        instruction_count = state.instruction_count

        continue_after_call(
          results,
          regs,
          rest,
          upvalues,
          proto,
          state,
          cont,
          frames,
          line,
          instruction_count,
          base,
          result_count
        )

      nil ->
        raise TypeError,
          value: "attempt to call a nil value" <> format_target_hint(name_hint),
          source: proto.source,
          call_stack: state.call_stack,
          line: line,
          error_kind: :call_nil,
          value_type: nil,
          state: state

      other ->
        case lookup_metamethod(other, "__call", state) do
          nil ->
            raise TypeError,
              value: "attempt to call a #{Value.type_name(other)} value" <> format_target_hint(name_hint),
              source: proto.source,
              call_stack: state.call_stack,
              line: line,
              error_kind: :call_non_function,
              value_type: value_type(other),
              state: state

          call_mm ->
            args = collect_args(regs, base + 1, total_args)
            state = stamp_tally(state, instruction_count)
            {results, state} = call_metamethod_of_call(call_mm, [other | args], state, proto, line)
            instruction_count = state.instruction_count

            continue_after_call(
              results,
              regs,
              rest,
              upvalues,
              proto,
              state,
              cont,
              frames,
              line,
              instruction_count,
              base,
              result_count
            )
        end
    end
  end

  # ── vararg ─────────────────────────────────────────────────────────────────

  defp do_execute([{:vararg, base, count} | rest], regs, upvalues, proto, state, cont, frames, line, instruction_count) do
    varargs = Map.get(proto, :varargs, [])

    {regs, state} =
      if count == 0 do
        # Unbounded vararg expansion: `length(varargs)` is runtime-dynamic and
        # can exceed the statically reserved register window, so grow lazily
        # before writing — the same contract the dispatcher's `write_varargs/4`
        # honors now that no fixed register buffer absorbs the overflow.
        n = length(varargs)
        regs = ensure_regs_capacity(regs, base + n)
        regs = write_many_to_regs(regs, base, varargs, n)

        {regs, %{state | multi_return_count: n}}
      else
        regs =
          Enum.reduce(0..(count - 1), regs, fn i, r ->
            put_elem(r, base + i, Enum.at(varargs, i))
          end)

        {regs, state}
      end

    do_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)
  end

  # ── return_vararg ──────────────────────────────────────────────────────────

  defp do_execute([{:return_vararg} | _rest], regs, _upvalues, proto, state, _cont, frames, line, instruction_count) do
    varargs = Map.get(proto, :varargs, [])

    case frames do
      pin when is_integer(pin) -> {varargs, regs, finish_instructions(state, instruction_count)}
      [frame | rest_frames] -> do_frame_return(varargs, regs, state, frame, rest_frames, line, instruction_count)
    end
  end

  # ── return (multi_return variant) ──────────────────────────────────────────

  defp do_execute(
         [{:return, base, {:multi_return, fixed_count}} | _rest],
         regs,
         _upvalues,
         _proto,
         state,
         _cont,
         frames,
         line,
         instruction_count
       ) do
    total = fixed_count + state.multi_return_count
    results = if total > 0, do: for(i <- 0..(total - 1), do: elem(regs, base + i)), else: []

    case frames do
      pin when is_integer(pin) -> {results, regs, finish_instructions(state, instruction_count)}
      [frame | rest_frames] -> do_frame_return(results, regs, state, frame, rest_frames, line, instruction_count)
    end
  end

  # ── return ─────────────────────────────────────────────────────────────────

  # Fast path: single-value return is by far the most common return shape
  # (every fib/factorial style recursion hits this every call). Avoid the
  # comprehension and Range allocation; just read one element.
  defp do_execute([{:return, base, 1} | _rest], regs, _upvalues, _proto, state, _cont, frames, line, instruction_count) do
    results = [elem(regs, base)]

    case frames do
      pin when is_integer(pin) -> {results, regs, finish_instructions(state, instruction_count)}
      [frame | rest_frames] -> do_frame_return(results, regs, state, frame, rest_frames, line, instruction_count)
    end
  end

  defp do_execute(
         [{:return, base, count} | _rest],
         regs,
         _upvalues,
         _proto,
         state,
         _cont,
         frames,
         line,
         instruction_count
       ) do
    results =
      cond do
        count == 0 ->
          []

        count < 0 ->
          init_count = -(count + 1)
          total = init_count + state.multi_return_count
          collect_args(regs, base, total)

        count > 0 ->
          collect_args(regs, base, count)
      end

    case frames do
      pin when is_integer(pin) -> {results, regs, finish_instructions(state, instruction_count)}
      [frame | rest_frames] -> do_frame_return(results, regs, state, frame, rest_frames, line, instruction_count)
    end
  end

  # ── Arithmetic operations ──────────────────────────────────────────────────
  #
  # Fast paths: when both operands are already numbers, skip the metamethod
  # lookup machinery entirely — numbers cannot carry metatables in Lua, so
  # the `try_binary_metamethod` dispatch is pure overhead. Same idea for
  # comparisons below. Integer-integer add/sub/mul go through `to_signed_int64`
  # for Lua 5.3 §3.4.1 wrap-around; mixed and float-only fall through to
  # native `+`/`-`/`*`.

  defp do_execute(
         [{:add, dest, a, b, _hint_a, _hint_b} | rest],
         regs,
         upvalues,
         proto,
         state,
         cont,
         frames,
         line,
         instruction_count
       )
       when is_integer(:erlang.element(a + 1, regs)) and is_integer(:erlang.element(b + 1, regs)) do
    sum = :erlang.element(a + 1, regs) + :erlang.element(b + 1, regs)
    regs = :erlang.setelement(dest + 1, regs, Numeric.to_signed_int64(sum))
    do_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)
  end

  defp do_execute(
         [{:add, dest, a, b, hint_a, hint_b} | rest],
         regs,
         upvalues,
         proto,
         state,
         cont,
         frames,
         line,
         instruction_count
       ) do
    val_a = elem(regs, a)
    val_b = elem(regs, b)

    if is_number(val_a) and is_number(val_b) do
      result =
        try do
          val_a + val_b
        rescue
          ArithmeticError -> Special.add(val_a, val_b)
        end

      regs = put_elem(regs, dest, result)
      do_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)
    else
      src = proto.source

      {result, new_state} =
        try_binary_metamethod("__add", val_a, val_b, state, fn ->
          safe_add(val_a, val_b, line, src, hint_a, hint_b, state)
        end)

      regs = put_elem(regs, dest, result)
      check_execute(rest, regs, upvalues, proto, new_state, cont, frames, line, instruction_count)
    end
  end

  defp do_execute(
         [{:subtract, dest, a, b, _hint_a, _hint_b} | rest],
         regs,
         upvalues,
         proto,
         state,
         cont,
         frames,
         line,
         instruction_count
       )
       when is_integer(:erlang.element(a + 1, regs)) and is_integer(:erlang.element(b + 1, regs)) do
    diff = :erlang.element(a + 1, regs) - :erlang.element(b + 1, regs)
    regs = :erlang.setelement(dest + 1, regs, Numeric.to_signed_int64(diff))
    do_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)
  end

  defp do_execute(
         [{:subtract, dest, a, b, hint_a, hint_b} | rest],
         regs,
         upvalues,
         proto,
         state,
         cont,
         frames,
         line,
         instruction_count
       ) do
    val_a = elem(regs, a)
    val_b = elem(regs, b)

    if is_number(val_a) and is_number(val_b) do
      result =
        try do
          val_a - val_b
        rescue
          ArithmeticError -> Special.sub(val_a, val_b)
        end

      regs = put_elem(regs, dest, result)
      do_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)
    else
      src = proto.source

      {result, new_state} =
        try_binary_metamethod("__sub", val_a, val_b, state, fn ->
          safe_subtract(val_a, val_b, line, src, hint_a, hint_b, state)
        end)

      regs = put_elem(regs, dest, result)
      check_execute(rest, regs, upvalues, proto, new_state, cont, frames, line, instruction_count)
    end
  end

  defp do_execute(
         [{:multiply, dest, a, b, _hint_a, _hint_b} | rest],
         regs,
         upvalues,
         proto,
         state,
         cont,
         frames,
         line,
         instruction_count
       )
       when is_integer(:erlang.element(a + 1, regs)) and is_integer(:erlang.element(b + 1, regs)) do
    prod = :erlang.element(a + 1, regs) * :erlang.element(b + 1, regs)
    regs = :erlang.setelement(dest + 1, regs, Numeric.to_signed_int64(prod))
    do_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)
  end

  defp do_execute(
         [{:multiply, dest, a, b, hint_a, hint_b} | rest],
         regs,
         upvalues,
         proto,
         state,
         cont,
         frames,
         line,
         instruction_count
       ) do
    val_a = elem(regs, a)
    val_b = elem(regs, b)

    if is_number(val_a) and is_number(val_b) do
      result =
        try do
          val_a * val_b
        rescue
          ArithmeticError -> Special.mul(val_a, val_b)
        end

      regs = put_elem(regs, dest, result)
      do_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)
    else
      src = proto.source

      {result, new_state} =
        try_binary_metamethod("__mul", val_a, val_b, state, fn ->
          safe_multiply(val_a, val_b, line, src, hint_a, hint_b, state)
        end)

      regs = put_elem(regs, dest, result)
      check_execute(rest, regs, upvalues, proto, new_state, cont, frames, line, instruction_count)
    end
  end

  defp do_execute(
         [{:divide, dest, a, b, hint_a, hint_b} | rest],
         regs,
         upvalues,
         proto,
         state,
         cont,
         frames,
         line,
         instruction_count
       ) do
    val_a = elem(regs, a)
    val_b = elem(regs, b)
    src = proto.source

    {result, new_state} =
      try_binary_metamethod("__div", val_a, val_b, state, fn ->
        safe_divide(val_a, val_b, line, src, hint_a, hint_b, state)
      end)

    regs = put_elem(regs, dest, result)
    check_execute(rest, regs, upvalues, proto, new_state, cont, frames, line, instruction_count)
  end

  defp do_execute(
         [{:floor_divide, dest, a, b, hint_a, hint_b} | rest],
         regs,
         upvalues,
         proto,
         state,
         cont,
         frames,
         line,
         instruction_count
       ) do
    val_a = elem(regs, a)
    val_b = elem(regs, b)
    src = proto.source

    {result, new_state} =
      try_binary_metamethod("__idiv", val_a, val_b, state, fn ->
        safe_floor_divide(val_a, val_b, line, src, hint_a, hint_b, state)
      end)

    regs = put_elem(regs, dest, result)
    check_execute(rest, regs, upvalues, proto, new_state, cont, frames, line, instruction_count)
  end

  defp do_execute(
         [{:modulo, dest, a, b, hint_a, hint_b} | rest],
         regs,
         upvalues,
         proto,
         state,
         cont,
         frames,
         line,
         instruction_count
       ) do
    val_a = elem(regs, a)
    val_b = elem(regs, b)
    src = proto.source

    {result, new_state} =
      try_binary_metamethod("__mod", val_a, val_b, state, fn ->
        safe_modulo(val_a, val_b, line, src, hint_a, hint_b, state)
      end)

    regs = put_elem(regs, dest, result)
    check_execute(rest, regs, upvalues, proto, new_state, cont, frames, line, instruction_count)
  end

  defp do_execute(
         [{:power, dest, a, b, hint_a, hint_b} | rest],
         regs,
         upvalues,
         proto,
         state,
         cont,
         frames,
         line,
         instruction_count
       ) do
    val_a = elem(regs, a)
    val_b = elem(regs, b)
    src = proto.source

    {result, new_state} =
      try_binary_metamethod("__pow", val_a, val_b, state, fn ->
        safe_power(val_a, val_b, line, src, hint_a, hint_b, state)
      end)

    regs = put_elem(regs, dest, result)
    check_execute(rest, regs, upvalues, proto, new_state, cont, frames, line, instruction_count)
  end

  # ── String concatenation ───────────────────────────────────────────────────

  defp do_execute(
         [{:concatenate, dest, a, b} | rest],
         regs,
         upvalues,
         proto,
         state,
         cont,
         frames,
         line,
         instruction_count
       ) do
    left = elem(regs, a)
    right = elem(regs, b)

    # Strings and numbers never consult `__concat`, even one set on the string
    # metatable. Two strings come first, without a coercion: the OOP benchmark
    # hammers this with `name .. " says " .. sound`.
    cond do
      is_binary(left) and is_binary(right) ->
        concat_strings(dest, left, right, rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)

      (is_binary(left) or is_lua_number(left)) and (is_binary(right) or is_lua_number(right)) ->
        src = proto.source
        left = concat_coerce(left, line, src, state)
        right = concat_coerce(right, line, src, state)
        concat_strings(dest, left, right, rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)

      true ->
        src = proto.source

        {result, new_state} =
          try_binary_metamethod("__concat", left, right, state, fn ->
            concat_checked(
              concat_coerce(left, line, src, state),
              concat_coerce(right, line, src, state),
              state,
              line,
              src
            )
          end)

        regs = put_elem(regs, dest, result)
        check_execute(rest, regs, upvalues, proto, new_state, cont, frames, line, instruction_count)
    end
  end

  # ── Bitwise operations ─────────────────────────────────────────────────────

  defp do_execute(
         [{:bitwise_and, dest, a, b, hint_a, hint_b} | rest],
         regs,
         upvalues,
         proto,
         state,
         cont,
         frames,
         line,
         instruction_count
       ) do
    val_a = elem(regs, a)
    val_b = elem(regs, b)
    src = proto.source

    {result, new_state} =
      try_binary_metamethod("__band", val_a, val_b, state, fn ->
        Numeric.to_signed_int64(
          Bitwise.band(to_integer!(val_a, line, src, hint_a, state), to_integer!(val_b, line, src, hint_b, state))
        )
      end)

    regs = put_elem(regs, dest, result)
    check_execute(rest, regs, upvalues, proto, new_state, cont, frames, line, instruction_count)
  end

  defp do_execute(
         [{:bitwise_or, dest, a, b, hint_a, hint_b} | rest],
         regs,
         upvalues,
         proto,
         state,
         cont,
         frames,
         line,
         instruction_count
       ) do
    val_a = elem(regs, a)
    val_b = elem(regs, b)
    src = proto.source

    {result, new_state} =
      try_binary_metamethod("__bor", val_a, val_b, state, fn ->
        Numeric.to_signed_int64(
          Bitwise.bor(to_integer!(val_a, line, src, hint_a, state), to_integer!(val_b, line, src, hint_b, state))
        )
      end)

    regs = put_elem(regs, dest, result)
    check_execute(rest, regs, upvalues, proto, new_state, cont, frames, line, instruction_count)
  end

  defp do_execute(
         [{:bitwise_xor, dest, a, b, hint_a, hint_b} | rest],
         regs,
         upvalues,
         proto,
         state,
         cont,
         frames,
         line,
         instruction_count
       ) do
    val_a = elem(regs, a)
    val_b = elem(regs, b)
    src = proto.source

    {result, new_state} =
      try_binary_metamethod("__bxor", val_a, val_b, state, fn ->
        Numeric.to_signed_int64(
          Bitwise.bxor(to_integer!(val_a, line, src, hint_a, state), to_integer!(val_b, line, src, hint_b, state))
        )
      end)

    regs = put_elem(regs, dest, result)
    check_execute(rest, regs, upvalues, proto, new_state, cont, frames, line, instruction_count)
  end

  defp do_execute(
         [{:shift_left, dest, a, b, hint_a, hint_b} | rest],
         regs,
         upvalues,
         proto,
         state,
         cont,
         frames,
         line,
         instruction_count
       ) do
    val_a = elem(regs, a)
    val_b = elem(regs, b)
    src = proto.source

    {result, new_state} =
      try_binary_metamethod("__shl", val_a, val_b, state, fn ->
        lua_shift_left(to_integer!(val_a, line, src, hint_a, state), to_integer!(val_b, line, src, hint_b, state))
      end)

    regs = put_elem(regs, dest, result)
    check_execute(rest, regs, upvalues, proto, new_state, cont, frames, line, instruction_count)
  end

  defp do_execute(
         [{:shift_right, dest, a, b, hint_a, hint_b} | rest],
         regs,
         upvalues,
         proto,
         state,
         cont,
         frames,
         line,
         instruction_count
       ) do
    val_a = elem(regs, a)
    val_b = elem(regs, b)
    src = proto.source

    {result, new_state} =
      try_binary_metamethod("__shr", val_a, val_b, state, fn ->
        lua_shift_right(to_integer!(val_a, line, src, hint_a, state), to_integer!(val_b, line, src, hint_b, state))
      end)

    regs = put_elem(regs, dest, result)
    check_execute(rest, regs, upvalues, proto, new_state, cont, frames, line, instruction_count)
  end

  defp do_execute(
         [{:bitwise_not, dest, source, hint} | rest],
         regs,
         upvalues,
         proto,
         state,
         cont,
         frames,
         line,
         instruction_count
       ) do
    val = elem(regs, source)
    src = proto.source

    {result, new_state} =
      try_unary_metamethod("__bnot", val, state, fn ->
        Numeric.to_signed_int64(Bitwise.bnot(to_integer!(val, line, src, hint, state)))
      end)

    regs = put_elem(regs, dest, result)
    check_execute(rest, regs, upvalues, proto, new_state, cont, frames, line, instruction_count)
  end

  # ── Constant-folded arithmetic ─────────────────────────────────────────────
  #
  # `Lua.Compiler.Peephole` folds the `load_constant` that materialised a
  # literal into the operation that consumes it, so `k` is a value rather
  # than a register index. Same three tiers as the register forms; the slow
  # path hands `k` to the same metamethod bridge, so `__add` / `__sub` /
  # `__mul` and the `(local 'n')` error suffix behave identically.

  defp do_execute(
         [{:add_k, dest, a, k, _hint_a} | rest],
         regs,
         upvalues,
         proto,
         state,
         cont,
         frames,
         line,
         instruction_count
       )
       when is_integer(:erlang.element(a + 1, regs)) and is_integer(k) do
    sum = :erlang.element(a + 1, regs) + k
    regs = :erlang.setelement(dest + 1, regs, Numeric.to_signed_int64(sum))
    do_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)
  end

  defp do_execute(
         [{:add_k, dest, a, k, hint_a} | rest],
         regs,
         upvalues,
         proto,
         state,
         cont,
         frames,
         line,
         instruction_count
       ) do
    val_a = elem(regs, a)

    if is_number(val_a) and is_number(k) do
      result =
        try do
          val_a + k
        rescue
          ArithmeticError -> Special.add(val_a, k)
        end

      regs = put_elem(regs, dest, result)
      do_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)
    else
      src = proto.source

      {result, new_state} =
        try_binary_metamethod("__add", val_a, k, state, fn ->
          safe_add(val_a, k, line, src, hint_a, nil, state)
        end)

      regs = put_elem(regs, dest, result)
      check_execute(rest, regs, upvalues, proto, new_state, cont, frames, line, instruction_count)
    end
  end

  defp do_execute(
         [{:subtract_k, dest, a, k, _hint_a} | rest],
         regs,
         upvalues,
         proto,
         state,
         cont,
         frames,
         line,
         instruction_count
       )
       when is_integer(:erlang.element(a + 1, regs)) and is_integer(k) do
    diff = :erlang.element(a + 1, regs) - k
    regs = :erlang.setelement(dest + 1, regs, Numeric.to_signed_int64(diff))
    do_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)
  end

  defp do_execute(
         [{:subtract_k, dest, a, k, hint_a} | rest],
         regs,
         upvalues,
         proto,
         state,
         cont,
         frames,
         line,
         instruction_count
       ) do
    val_a = elem(regs, a)

    if is_number(val_a) and is_number(k) do
      result =
        try do
          val_a - k
        rescue
          ArithmeticError -> Special.sub(val_a, k)
        end

      regs = put_elem(regs, dest, result)
      do_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)
    else
      src = proto.source

      {result, new_state} =
        try_binary_metamethod("__sub", val_a, k, state, fn ->
          safe_subtract(val_a, k, line, src, hint_a, nil, state)
        end)

      regs = put_elem(regs, dest, result)
      check_execute(rest, regs, upvalues, proto, new_state, cont, frames, line, instruction_count)
    end
  end

  defp do_execute(
         [{:multiply_k, dest, a, k, _hint_a} | rest],
         regs,
         upvalues,
         proto,
         state,
         cont,
         frames,
         line,
         instruction_count
       )
       when is_integer(:erlang.element(a + 1, regs)) and is_integer(k) do
    prod = :erlang.element(a + 1, regs) * k
    regs = :erlang.setelement(dest + 1, regs, Numeric.to_signed_int64(prod))
    do_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)
  end

  defp do_execute(
         [{:multiply_k, dest, a, k, hint_a} | rest],
         regs,
         upvalues,
         proto,
         state,
         cont,
         frames,
         line,
         instruction_count
       ) do
    val_a = elem(regs, a)

    if is_number(val_a) and is_number(k) do
      result =
        try do
          val_a * k
        rescue
          ArithmeticError -> Special.mul(val_a, k)
        end

      regs = put_elem(regs, dest, result)
      do_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)
    else
      src = proto.source

      {result, new_state} =
        try_binary_metamethod("__mul", val_a, k, state, fn ->
          safe_multiply(val_a, k, line, src, hint_a, nil, state)
        end)

      regs = put_elem(regs, dest, result)
      check_execute(rest, regs, upvalues, proto, new_state, cont, frames, line, instruction_count)
    end
  end

  # ── Comparison operations ──────────────────────────────────────────────────

  # Comparison fast paths: number-vs-number and string-vs-string skip the
  # metamethod machinery — neither primitive type can carry __eq/__lt/__le.

  defp do_execute([{:equal, dest, a, b} | rest], regs, upvalues, proto, state, cont, frames, line, instruction_count) do
    val_a = elem(regs, a)
    val_b = elem(regs, b)

    cond do
      is_number(val_a) and is_number(val_b) ->
        regs = put_elem(regs, dest, val_a == val_b)
        do_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)

      is_binary(val_a) and is_binary(val_b) ->
        regs = put_elem(regs, dest, val_a == val_b)
        do_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)

      true ->
        {result, new_state} =
          try_equality_metamethod(val_a, val_b, state, fn -> lua_equal(val_a, val_b) end)

        regs = put_elem(regs, dest, result)
        check_execute(rest, regs, upvalues, proto, new_state, cont, frames, line, instruction_count)
    end
  end

  defp do_execute([{:less_than, dest, a, b} | rest], regs, upvalues, proto, state, cont, frames, line, instruction_count) do
    val_a = elem(regs, a)
    val_b = elem(regs, b)

    cond do
      is_number(val_a) and is_number(val_b) ->
        regs = put_elem(regs, dest, val_a < val_b)
        do_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)

      is_binary(val_a) and is_binary(val_b) ->
        regs = put_elem(regs, dest, val_a < val_b)
        do_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)

      true ->
        {result, new_state} = compare_lt(val_a, val_b, state, line, proto.source)

        regs = put_elem(regs, dest, result)
        check_execute(rest, regs, upvalues, proto, new_state, cont, frames, line, instruction_count)
    end
  end

  defp do_execute([{:less_equal, dest, a, b} | rest], regs, upvalues, proto, state, cont, frames, line, instruction_count) do
    val_a = elem(regs, a)
    val_b = elem(regs, b)

    cond do
      is_number(val_a) and is_number(val_b) ->
        regs = put_elem(regs, dest, val_a <= val_b)
        do_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)

      is_binary(val_a) and is_binary(val_b) ->
        regs = put_elem(regs, dest, val_a <= val_b)
        do_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)

      true ->
        {result, new_state} = compare_le(val_a, val_b, state, line, proto.source)

        regs = put_elem(regs, dest, result)
        check_execute(rest, regs, upvalues, proto, new_state, cont, frames, line, instruction_count)
    end
  end

  # ── Constant-folded comparisons ────────────────────────────────────────────
  #
  # A literal can never carry a metatable, so the fast paths fire whenever
  # the register side is a number or a binary. Anything else routes through
  # the same metamethod helpers as the register forms.

  defp do_execute([{:equal_k, dest, a, k} | rest], regs, upvalues, proto, state, cont, frames, line, instruction_count) do
    val_a = elem(regs, a)

    cond do
      is_number(val_a) and is_number(k) ->
        regs = put_elem(regs, dest, val_a == k)
        do_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)

      is_binary(val_a) and is_binary(k) ->
        regs = put_elem(regs, dest, val_a == k)
        do_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)

      true ->
        {result, new_state} = try_equality_metamethod(val_a, k, state, fn -> lua_equal(val_a, k) end)

        regs = put_elem(regs, dest, result)
        check_execute(rest, regs, upvalues, proto, new_state, cont, frames, line, instruction_count)
    end
  end

  defp do_execute(
         [{:less_than_k, dest, a, k} | rest],
         regs,
         upvalues,
         proto,
         state,
         cont,
         frames,
         line,
         instruction_count
       ) do
    val_a = elem(regs, a)

    cond do
      is_number(val_a) and is_number(k) ->
        regs = put_elem(regs, dest, val_a < k)
        do_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)

      is_binary(val_a) and is_binary(k) ->
        regs = put_elem(regs, dest, val_a < k)
        do_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)

      true ->
        {result, new_state} = compare_lt(val_a, k, state, line, proto.source)

        regs = put_elem(regs, dest, result)
        check_execute(rest, regs, upvalues, proto, new_state, cont, frames, line, instruction_count)
    end
  end

  defp do_execute(
         [{:less_equal_k, dest, a, k} | rest],
         regs,
         upvalues,
         proto,
         state,
         cont,
         frames,
         line,
         instruction_count
       ) do
    val_a = elem(regs, a)

    cond do
      is_number(val_a) and is_number(k) ->
        regs = put_elem(regs, dest, val_a <= k)
        do_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)

      is_binary(val_a) and is_binary(k) ->
        regs = put_elem(regs, dest, val_a <= k)
        do_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)

      true ->
        {result, new_state} = compare_le(val_a, k, state, line, proto.source)

        regs = put_elem(regs, dest, result)
        check_execute(rest, regs, upvalues, proto, new_state, cont, frames, line, instruction_count)
    end
  end

  defp do_execute(
         [{:greater_than, dest, a, b} | rest],
         regs,
         upvalues,
         proto,
         state,
         cont,
         frames,
         line,
         instruction_count
       ) do
    val_a = elem(regs, a)
    val_b = elem(regs, b)

    cond do
      is_number(val_a) and is_number(val_b) ->
        regs = put_elem(regs, dest, val_a > val_b)
        do_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)

      is_binary(val_a) and is_binary(val_b) ->
        regs = put_elem(regs, dest, val_a > val_b)
        do_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)

      true ->
        # Lua 5.3 §3.4.4: a > b is translated to b < a, which dispatches __lt.
        {result, new_state} = compare_lt(val_b, val_a, state, line, proto.source)

        regs = put_elem(regs, dest, result)
        check_execute(rest, regs, upvalues, proto, new_state, cont, frames, line, instruction_count)
    end
  end

  defp do_execute(
         [{:greater_equal, dest, a, b} | rest],
         regs,
         upvalues,
         proto,
         state,
         cont,
         frames,
         line,
         instruction_count
       ) do
    val_a = elem(regs, a)
    val_b = elem(regs, b)

    cond do
      is_number(val_a) and is_number(val_b) ->
        regs = put_elem(regs, dest, val_a >= val_b)
        do_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)

      is_binary(val_a) and is_binary(val_b) ->
        regs = put_elem(regs, dest, val_a >= val_b)
        do_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)

      true ->
        # Lua 5.3 §3.4.4: a >= b is translated to b <= a.
        {result, new_state} = compare_le(val_b, val_a, state, line, proto.source)

        regs = put_elem(regs, dest, result)
        check_execute(rest, regs, upvalues, proto, new_state, cont, frames, line, instruction_count)
    end
  end

  defp do_execute([{:not_equal, dest, a, b} | rest], regs, upvalues, proto, state, cont, frames, line, instruction_count) do
    val_a = elem(regs, a)
    val_b = elem(regs, b)

    cond do
      is_number(val_a) and is_number(val_b) ->
        regs = put_elem(regs, dest, val_a != val_b)
        do_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)

      is_binary(val_a) and is_binary(val_b) ->
        regs = put_elem(regs, dest, val_a != val_b)
        do_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)

      true ->
        {eq_result, new_state} =
          try_equality_metamethod(val_a, val_b, state, fn -> lua_equal(val_a, val_b) end)

        regs = put_elem(regs, dest, not eq_result)
        check_execute(rest, regs, upvalues, proto, new_state, cont, frames, line, instruction_count)
    end
  end

  # ── Unary operations ───────────────────────────────────────────────────────

  defp do_execute(
         [{:negate, dest, source, hint} | rest],
         regs,
         upvalues,
         proto,
         state,
         cont,
         frames,
         line,
         instruction_count
       ) do
    val = elem(regs, source)
    src = proto.source
    {result, new_state} = try_unary_metamethod("__unm", val, state, fn -> safe_negate(val, line, src, hint, state) end)
    regs = put_elem(regs, dest, result)
    check_execute(rest, regs, upvalues, proto, new_state, cont, frames, line, instruction_count)
  end

  defp do_execute([{:not, dest, source} | rest], regs, upvalues, proto, state, cont, frames, line, instruction_count) do
    result = not Value.truthy?(elem(regs, source))
    regs = put_elem(regs, dest, result)
    do_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)
  end

  defp do_execute([{:length, dest, source} | rest], regs, upvalues, proto, state, cont, frames, line, instruction_count) do
    value = elem(regs, source)

    {result, new_state} =
      try_length(value, state, fn ->
        case value do
          {:tref, id} ->
            table = table_value(state, id)
            Table.length(table)

          v when is_binary(v) ->
            byte_size(v)

          v when is_list(v) ->
            length(v)

          _ ->
            raise_length_type_error(value, line, proto.source, state)
        end
      end)

    regs = put_elem(regs, dest, result)
    check_execute(rest, regs, upvalues, proto, new_state, cont, frames, line, instruction_count)
  end

  # ── new_table ──────────────────────────────────────────────────────────────

  defp do_execute(
         [{:new_table, dest, _array_hint, _hash_hint} | rest],
         regs,
         upvalues,
         proto,
         state,
         cont,
         frames,
         line,
         instruction_count
       ) do
    {tref, state} = State.alloc_table(state)
    regs = put_elem(regs, dest, tref)
    check_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)
  end

  # ── get_table ──────────────────────────────────────────────────────────────

  defp do_execute(
         [{:get_table, dest, table_reg, key_reg, name_hint} | rest],
         regs,
         upvalues,
         proto,
         state,
         cont,
         frames,
         line,
         instruction_count
       ) do
    table_val = elem(regs, table_reg)
    key = elem(regs, key_reg)

    case table_val do
      {:tref, id} when is_integer(key) and key >= 1 ->
        # Split-storage fast path: dense positive integers live in the array.
        table = table_value(state, id)

        case Table.get(table, key) do
          nil ->
            case :erlang.map_get(:metatable, table) do
              nil ->
                regs = put_elem(regs, dest, nil)
                do_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)

              _ ->
                {value, state} = index_value(table_val, key, state, line, proto.source, name_hint)
                regs = put_elem(regs, dest, value)
                check_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)
            end

          value ->
            regs = put_elem(regs, dest, value)
            do_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)
        end

      {:tref, id} when is_integer(key) or is_binary(key) ->
        # Non-positive integer / string key: read straight from the hash map.
        table = table_value(state, id)

        case :erlang.map_get(:data, table) do
          %{^key => value} ->
            regs = put_elem(regs, dest, value)
            do_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)

          _data ->
            case :erlang.map_get(:metatable, table) do
              nil ->
                regs = put_elem(regs, dest, nil)
                do_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)

              _ ->
                {value, state} = index_value(table_val, key, state, line, proto.source, name_hint)
                regs = put_elem(regs, dest, value)
                check_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)
            end
        end

      _ ->
        {value, state} = index_value(table_val, key, state, line, proto.source, name_hint)
        regs = put_elem(regs, dest, value)
        check_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)
    end
  end

  # ── set_table ──────────────────────────────────────────────────────────────

  defp do_execute(
         [{:set_table, table_reg, key_reg, value_reg, name_hint} | rest],
         regs,
         upvalues,
         proto,
         state,
         cont,
         frames,
         line,
         instruction_count
       ) do
    table_val = elem(regs, table_reg)

    case table_val do
      {:tref, id} ->
        key = elem(regs, key_reg)
        value = elem(regs, value_reg)

        state =
          case table_value(state, id) do
            %{metatable: nil} = table ->
              dispatcher_raw_set(table, id, key, value, state, proto, line)

            _ ->
              state = newindex_at(table_val, key, value, state, line, proto.source)
              gc(state, regs, frames)
          end

        do_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)

      _ ->
        raise_index_type_error(table_val, line, proto.source, name_hint, state)
    end
  end

  # ── get_field ──────────────────────────────────────────────────────────────

  defp do_execute(
         [{:get_field, dest, table_reg, name, name_hint} | rest],
         regs,
         upvalues,
         proto,
         state,
         cont,
         frames,
         line,
         instruction_count
       ) do
    table_val = elem(regs, table_reg)

    case table_val do
      {:tref, id} ->
        table = table_value(state, id)

        # Fast path: table value present and (in the metatable check) no
        # metatable, so __index dispatch is irrelevant. `name` is always a
        # binary at codegen time, so normalize_key is a no-op — skip it.
        # Avoids the full table_index/index_value pipeline for the dominant
        # case (global lookups, plain field access).
        case :erlang.map_get(:data, table) do
          %{^name => value} ->
            regs = put_elem(regs, dest, value)
            do_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)

          _data ->
            case :erlang.map_get(:metatable, table) do
              nil ->
                regs = put_elem(regs, dest, nil)
                do_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)

              _ ->
                {value, state} = index_value(table_val, name, state, line, proto.source, name_hint)
                regs = put_elem(regs, dest, value)
                check_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)
            end
        end

      _ ->
        {value, state} = index_value(table_val, name, state, line, proto.source, name_hint)
        regs = put_elem(regs, dest, value)
        check_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)
    end
  end

  # ── get_field_upvalue ──────────────────────────────────────────────────────
  #
  # `Lua.Compiler.Peephole` fuses `get_upvalue` + `get_field` into this — the
  # shape of every global read outside the chunk itself. Identical to
  # `:get_field` except the table comes from the upvalue cell instead of a
  # scratch register.

  defp do_execute(
         [{:get_field_upvalue, dest, index, name, name_hint} | rest],
         regs,
         upvalues,
         proto,
         state,
         cont,
         frames,
         line,
         instruction_count
       ) do
    cell_ref = elem(upvalues, index)
    table_val = cell_value(state, cell_ref)

    case table_val do
      {:tref, id} ->
        table = table_value(state, id)

        case :erlang.map_get(:data, table) do
          %{^name => value} ->
            regs = put_elem(regs, dest, value)
            do_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)

          _data ->
            case :erlang.map_get(:metatable, table) do
              nil ->
                regs = put_elem(regs, dest, nil)
                do_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)

              _ ->
                {value, state} = index_value(table_val, name, state, line, proto.source, name_hint)
                regs = put_elem(regs, dest, value)
                check_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)
            end
        end

      _ ->
        {value, state} = index_value(table_val, name, state, line, proto.source, name_hint)
        regs = put_elem(regs, dest, value)
        check_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)
    end
  end

  # ── set_field_upvalue ──────────────────────────────────────────────────────
  #
  # The `set_field` mirror of the fusion above — every global write.

  defp do_execute(
         [{:set_field_upvalue, index, name, value_reg, name_hint} | rest],
         regs,
         upvalues,
         proto,
         state,
         cont,
         frames,
         line,
         instruction_count
       ) do
    cell_ref = elem(upvalues, index)
    table_val = cell_value(state, cell_ref)

    case table_val do
      {:tref, id} ->
        value = elem(regs, value_reg)

        # As `:set_table`: only a write through a metatable needs the check.
        state =
          case table_value(state, id) do
            %{metatable: nil} = table ->
              dispatcher_raw_set(table, id, name, value, state, proto, line)

            _ ->
              state = newindex_at(table_val, name, value, state, line, proto.source)
              gc(state, regs, frames)
          end

        do_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)

      _ ->
        raise_index_type_error(table_val, line, proto.source, name_hint, state)
    end
  end

  # ── set_field ──────────────────────────────────────────────────────────────

  defp do_execute(
         [{:set_field, table_reg, name, value_reg, name_hint} | rest],
         regs,
         upvalues,
         proto,
         state,
         cont,
         frames,
         line,
         instruction_count
       ) do
    table_val = elem(regs, table_reg)

    case table_val do
      {:tref, id} ->
        value = elem(regs, value_reg)

        # As `:set_table`: only a write through a metatable needs the check.
        state =
          case table_value(state, id) do
            %{metatable: nil} = table ->
              dispatcher_raw_set(table, id, name, value, state, proto, line)

            _ ->
              state = newindex_at(table_val, name, value, state, line, proto.source)
              gc(state, regs, frames)
          end

        do_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)

      _ ->
        raise_index_type_error(table_val, line, proto.source, name_hint, state)
    end
  end

  # ── set_list (multi-return variant) ───────────────────────────────────────

  defp do_execute(
         [{:set_list, table_reg, start, {:multi, init_count}, offset} | rest],
         regs,
         upvalues,
         proto,
         state,
         cont,
         frames,
         line,
         instruction_count
       ) do
    {:tref, id} = elem(regs, table_reg)
    total = init_count + state.multi_return_count

    {instruction_count, state} = charge_set_list(state, instruction_count, total)

    state =
      State.update_table(state, {:tref, id}, fn table ->
        Table.put_many(table, set_list_pairs(regs, start, total, offset))
      end)

    do_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)
  end

  # ── set_list ───────────────────────────────────────────────────────────────

  defp do_execute(
         [{:set_list, table_reg, start, count, offset} | rest],
         regs,
         upvalues,
         proto,
         state,
         cont,
         frames,
         line,
         instruction_count
       ) do
    {:tref, id} = elem(regs, table_reg)
    total = if count == 0, do: state.multi_return_count, else: count

    {instruction_count, state} = charge_set_list(state, instruction_count, total)

    state =
      State.update_table(state, {:tref, id}, fn table ->
        Table.put_many(table, set_list_pairs(regs, start, total, offset))
      end)

    do_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)
  end

  # ── self ───────────────────────────────────────────────────────────────────

  defp do_execute(
         [{:self, base, obj_reg, method_name, name_hint} | rest],
         regs,
         upvalues,
         proto,
         state,
         cont,
         frames,
         line,
         instruction_count
       ) do
    obj = elem(regs, obj_reg)

    # A method the object holds itself runs no Lua code and makes nothing, so
    # it needs no collection check.
    case raw_method(obj, method_name, state) do
      nil ->
        {func, state} = index_value(obj, method_name, state, line, proto.source, name_hint)

        regs = put_elem(regs, base + 1, obj)
        regs = put_elem(regs, base, func)
        check_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)

      func ->
        regs = put_elem(regs, base + 1, obj)
        regs = put_elem(regs, base, func)
        do_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)
    end
  end

  # ── Catch-all for unimplemented instructions ───────────────────────────────

  defp do_execute([instr | _rest], _regs, _upvalues, _proto, _state, _cont, _frames, _line, _instruction_count) do
    raise InternalError, value: "unimplemented instruction: #{inspect(instr)}"
  end

  # Charges a full batch of constructor values before storing it; see
  # `Lua.VM.Limits.charge_constructor!/3`. The charge is stamped at once, as
  # `concat_strings` does.
  defp charge_set_list(state, instruction_count, total) do
    if total >= Limits.constructor_batch() do
      instruction_count = Limits.charge_constructor!(state, instruction_count, total)
      {instruction_count, stamp_tally(state, instruction_count)}
    else
      {instruction_count, state}
    end
  end

  # Builds the ordered `{key, value}` list for a `:set_list` run: value `k`
  # (0-based) reads from register `start + k` and lands at key
  # `offset + k + 1`. Walks back-to-front so the list is in ascending-key
  # (insertion) order with O(1) prepends, then `Table.put_many/2` applies it
  # in a single struct rebuild — matching the old per-slot `Table.put/3`
  # fold exactly. A `total` of 0 yields `[]` and leaves the table untouched.
  defp set_list_pairs(regs, start, total, offset) do
    set_list_pairs(regs, start, offset, total - 1, [])
  end

  defp set_list_pairs(_regs, _start, _offset, k, acc) when k < 0, do: acc

  defp set_list_pairs(regs, start, offset, k, acc) do
    set_list_pairs(regs, start, offset, k - 1, [{offset + k + 1, elem(regs, start + k)} | acc])
  end

  # ── do_frame_return — restore caller context after a Lua function returns ──

  # Stamp the running tally into the state at a top-of-evaluation terminal
  # so the entry wrapper (`call_function_uncharged/3`, `execute/5`)
  # can carry it back across an engine boundary. Only ever fired when the
  # frame stack is empty — i.e. the interpreter sub-evaluation as a whole
  # is unwinding — never per intra-evaluation return, so the default
  # `:infinity` path pays only at boundaries, exactly like the call-frame
  # bookkeeping it sits beside.
  defp finish_instructions(state, instruction_count), do: stamp_tally(state, instruction_count)

  @compile {:inline, table_value: 2}
  defp table_value(%{tables: tables} = state, id) do
    case tables do
      %{^id => table} -> table
      _ -> State.dangling_table!(state)
    end
  end

  @compile {:inline, raw_method: 3}
  defp raw_method({:tref, id}, name, state) do
    case :erlang.map_get(:data, table_value(state, id)) do
      %{^name => value} -> value
      _data -> nil
    end
  end

  defp raw_method(_obj, _name, _state), do: nil

  # `State.put_table/3` without the call when the write barrier has nothing to
  # record, which is every write on a state that was never collected. Anything
  # else goes through the barrier.
  @compile {:inline, store_table: 3}
  defp store_table(%{gc: %{young_from: young_from}, tables: tables} = state, id, table) when id >= young_from,
    do: %{state | tables: :maps.put(id, table, tables)}

  defp store_table(state, id, table), do: State.put_table(state, id, table)

  @compile {:inline, cell_value: 2}
  # A missing cell was freed by a collection. Reading it as nil would let a script
  # take another branch without a word, so it raises. The match costs nothing extra
  # when the cell is there.
  defp cell_value(%{upvalue_cells: cells} = state, cell_ref) do
    case cells do
      %{^cell_ref => value} -> value
      _ -> State.dangling_cell!(state)
    end
  end

  # Run before every native function, so none starts once the deadline has
  # passed. Inlined so a state with no deadline pays no call for it.
  @compile {:inline, check_deadline: 1}
  defp check_deadline(%State{deadline: :infinity} = state), do: state
  defp check_deadline(state), do: State.check_deadline!(state)

  # `Lua.VM.State.deadline_stride/0`, repeated to avoid a compile-time dependency.
  @deadline_stride 256

  # Under a finite budget or a deadline the tick also stamps the tally into the
  # struct, so work charged behind a bridge is folded back in (see `State.tick!/2`).
  # A call rebuilds the struct anyway, so it takes only the tally from
  # `tick_call/2` and writes it in that rebuild. The two do not share a body
  # because the compiler inlines one level only.
  @compile {:inline, tick: 2, tick_call: 2, check_call_depth: 2, stamp_tally: 2}

  # The tick that needs nothing from `State.tick!/2`: under the budget, with the
  # clock not due.
  defguardp plain_tick(max, deadline, recorded, instruction_count)
            when recorded <= instruction_count and instruction_count + 1 < max and
                   (deadline == :infinity or
                      (is_integer(deadline) and rem(instruction_count, @deadline_stride) != @deadline_stride - 1))

  defp tick(%State{max_instructions: :infinity, deadline: :infinity} = state, instruction_count),
    do: {state, instruction_count}

  defp tick(%State{max_instructions: max, deadline: deadline, instruction_count: recorded} = state, instruction_count)
       when plain_tick(max, deadline, recorded, instruction_count) do
    instruction_count = instruction_count + 1
    {%{state | instruction_count: instruction_count}, instruction_count}
  end

  defp tick(state, instruction_count) do
    instruction_count = State.tick!(state, instruction_count)
    {%{state | instruction_count: instruction_count}, instruction_count}
  end

  defp tick_call(%State{max_instructions: :infinity, deadline: :infinity}, instruction_count), do: instruction_count

  defp tick_call(%State{max_instructions: max, deadline: deadline, instruction_count: recorded}, instruction_count)
       when plain_tick(max, deadline, recorded, instruction_count), do: instruction_count + 1

  defp tick_call(state, instruction_count), do: State.tick!(state, instruction_count)

  # The overflow error carries the state, so it has to hold the new tally.
  defp check_call_depth(%State{max_call_depth: max, call_depth: depth}, _instruction_count)
       when max == :infinity or depth < max, do: :ok

  defp check_call_depth(state, instruction_count),
    do: State.check_call_depth!(%{state | instruction_count: instruction_count})

  defp stamp_tally(%State{instruction_count: recorded} = state, instruction_count) when recorded >= instruction_count,
    do: state

  defp stamp_tally(state, instruction_count), do: State.stamp_tally(state, instruction_count)

  defp do_frame_return(results, _callee_regs, state, frame, rest_frames, _line, instruction_count) do
    %{
      rest: rest,
      cont: caller_cont,
      regs: caller_regs,
      upvalues: caller_upvalues,
      proto: caller_proto,
      base: base,
      result_count: result_count,
      open_upvalues: saved_open_upvalues
    } = frame

    # The caller goes on at the line of its call, which its stack entry holds;
    # the line handed in is wherever the callee finished.
    [{_source, line, _hint} | call_stack] = state.call_stack

    state = %{
      state
      | call_stack: call_stack,
        call_depth: state.call_depth - 1,
        open_upvalues: saved_open_upvalues
    }

    case result_count do
      -1 ->
        # Return-position call (return f()): pass results to the caller's caller
        case rest_frames do
          pin when is_integer(pin) ->
            {results, caller_regs, finish_instructions(state, instruction_count)}

          [outer_frame | outer_rest_frames] ->
            do_frame_return(results, caller_regs, state, outer_frame, outer_rest_frames, line, instruction_count)
        end

      -2 ->
        # Multi-return expansion: place all results into caller regs from base
        results_list = List.wrap(results)
        count = length(results_list)
        caller_regs = ensure_regs_capacity(caller_regs, base + count)
        caller_regs = write_many_to_regs(caller_regs, base, results_list, count)

        state = %{state | multi_return_count: count}

        do_execute(
          rest,
          caller_regs,
          caller_upvalues,
          caller_proto,
          state,
          caller_cont,
          rest_frames,
          line,
          instruction_count
        )

      0 ->
        # No results captured
        do_execute(
          rest,
          caller_regs,
          caller_upvalues,
          caller_proto,
          state,
          caller_cont,
          rest_frames,
          line,
          instruction_count
        )

      1 ->
        # Fast path: single-result return (the overwhelmingly common case,
        # e.g. `return fib(n-1) + fib(n-2)` in fib). Skip the loop overhead.
        # `results` may be an empty list (function fell off end with no
        # explicit return) — Lua spec says missing returns yield nil.
        first =
          case results do
            [] -> nil
            [v | _] -> v
            v -> v
          end

        caller_regs = ensure_regs_capacity(caller_regs, base + 1)
        caller_regs = :erlang.setelement(base + 1, caller_regs, first)

        do_execute(
          rest,
          caller_regs,
          caller_upvalues,
          caller_proto,
          state,
          caller_cont,
          rest_frames,
          line,
          instruction_count
        )

      n when n > 0 ->
        # Fixed count: place first n results into caller regs from base
        results_list = List.wrap(results)
        caller_regs = ensure_regs_capacity(caller_regs, base + n)
        caller_regs = write_list_to_regs_n(caller_regs, base, results_list, n)

        do_execute(
          rest,
          caller_regs,
          caller_upvalues,
          caller_proto,
          state,
          caller_cont,
          rest_frames,
          line,
          instruction_count
        )
    end
  end

  # ── Collection while running ────────────────────────────────────────────
  #
  # Called after whatever may have allocated, once the result is in a register.
  # The next instruction, after one that may have allocated. Both ways on are
  # tail calls, so while no check is due the loop keeps nothing on the stack
  # across it.
  @compile {:inline, check_execute: 9}
  defp check_execute(
         rest,
         regs,
         upvalues,
         proto,
         %{next_id: next_id, gc_at: at} = state,
         cont,
         frames,
         line,
         instruction_count
       )
       when next_id >= at do
    collect_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)
  end

  defp check_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count) do
    do_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)
  end

  defp collect_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count) do
    open = state.open_upvalues
    state = GC.step(state, pin(frames), fn -> frame_roots(frames, [roots(regs, open)]) end)
    do_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)
  end

  # The check for where the loop goes on to more than the next instruction.
  @compile {:inline, gc: 3}
  defp gc(%{next_id: next_id, gc_at: at} = state, regs, frames) when next_id >= at do
    open = state.open_upvalues
    GC.step(state, pin(frames), fn -> frame_roots(frames, [roots(regs, open)]) end)
  end

  defp gc(state, _regs, _frames), do: state

  # The same check before what a native call gave back is returned on. The
  # results are not in a register, so they are roots of their own.
  defp gc_returning(%{next_id: next_id, gc_at: at} = state, results, regs, frames) when next_id >= at do
    open = state.open_upvalues
    GC.step(state, pin(frames), fn -> frame_roots(frames, [results, roots(regs, open)]) end)
  end

  defp gc_returning(state, _results, _regs, _frames), do: state

  defp pin([_frame | rest]), do: pin(rest)
  defp pin(pin) when is_integer(pin), do: pin

  defp frame_roots([frame | rest], acc) do
    %{regs: regs, open_upvalues: open} = frame
    frame_roots(rest, [roots(regs, open) | acc])
  end

  defp frame_roots(pin, acc) when is_integer(pin), do: acc

  # A running function needs no root for its upvalues or its extra arguments:
  # its caller still holds it and them in registers, or they are older than
  # the loop, which keeps everything that old. A tail call that dropped the
  # caller's frame would end that. An open cell is only here, though.
  defp roots(regs, open), do: [regs, for({_reg, id} <- open, do: {:upvalue_cell, id})]

  # ── continue_after_call — place results for native/metamethod calls ─────────

  defp continue_after_call(
         results,
         regs,
         rest,
         upvalues,
         proto,
         state,
         cont,
         frames,
         line,
         instruction_count,
         base,
         result_count
       ) do
    case result_count do
      -1 ->
        # Results from this native call become the return from the current function
        state = gc_returning(state, results, regs, frames)

        case frames do
          pin when is_integer(pin) -> {results, regs, finish_instructions(state, instruction_count)}
          [frame | rest_frames] -> do_frame_return(results, regs, state, frame, rest_frames, line, instruction_count)
        end

      -2 ->
        results_list = List.wrap(results)
        count = length(results_list)
        regs = ensure_regs_capacity(regs, base + count)
        regs = write_many_to_regs(regs, base, results_list, count)

        state = %{state | multi_return_count: count}
        check_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)

      0 ->
        check_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)

      1 ->
        first =
          case results do
            [] -> nil
            [v | _] -> v
            v -> v
          end

        regs = ensure_regs_capacity(regs, base + 1)
        regs = :erlang.setelement(base + 1, regs, first)
        check_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)

      n when n > 0 ->
        results_list = List.wrap(results)
        regs = ensure_regs_capacity(regs, base + n)
        regs = write_list_to_regs_n(regs, base, results_list, n)

        check_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)
    end
  end

  # ── ensure_regs_capacity — grow a register tuple when multi-return overflows ─
  #
  # The compiler sizes register tuples for the syntactic call site, but a
  # multi-return call can produce more values than the caller statically
  # reserved (e.g. `string.char(range(0, 255))` returns 256 values from a
  # recursive helper). Rather than pre-allocate for the pathological case,
  # grow the tuple lazily here and keep the common case to a single
  # `put_elem`. `needed_size` is the total number of slots we must be able
  # to write to (i.e. base + count), so capacity must be at least that.
  defp ensure_regs_capacity(regs, needed_size) when is_tuple(regs) do
    current_size = tuple_size(regs)

    if needed_size > current_size do
      # Append nil slots with a small headroom so back-to-back expansions
      # don't repeatedly reallocate.
      extra = needed_size - current_size + 16
      List.to_tuple(Tuple.to_list(regs) ++ List.duplicate(nil, extra))
    else
      regs
    end
  end

  # ── find_loop_exit — scan cont for the nearest {:loop_exit, _} marker ──────

  defp find_loop_exit([{:loop_exit, exit_is} | rest_cont]), do: {exit_is, rest_cont}
  defp find_loop_exit([_ | rest_cont]), do: find_loop_exit(rest_cont)
  defp find_loop_exit([]), do: raise(InternalError, value: "break outside loop")

  # ── charge_goto — a backward goto is a loop back-edge ─────────────────────

  defp charge_goto(:backward, state, instruction_count), do: tick(state, instruction_count)
  defp charge_goto(:forward, state, instruction_count), do: {state, instruction_count}

  # ── call_value — invoke a function for generic_for iterator ───────────────
  #
  # Charged like `call_resolving_call_metamethod/4`, except that a native
  # iterator is charged only when reached through `__call`.

  defp call_value(callable, args, proto, state, line), do: call_value(callable, args, proto, state, line, 0)

  defp call_value({:lua_closure, _, _} = closure, args, proto, state, line, _hops),
    do: call_from_script(closure, args, state, proto, line)

  defp call_value({:compiled_closure, _, _} = closure, args, proto, state, line, _hops),
    do: call_from_script(closure, args, state, proto, line)

  defp call_value({:native_func, _} = native, args, proto, %State{call_depth: depth} = state, line, hops) when hops > 0 do
    {results, new_state} = call_value(native, args, proto, State.charge_call!(state), line, 0)
    {results, %{new_state | call_depth: depth}}
  end

  defp call_value({:native_func, fun}, args, proto, state, line, _hops) do
    # Same source-position bridge as the `:call` opcode's native dispatch.
    # Used by `for` loop iteration when the iterator is native.
    state = check_deadline(state)
    prev_pos = Process.get(@position_key, @unset)
    set_position(line, proto.source)

    try do
      case fun.(args, state) do
        {results, %State{} = new_state} when is_list(results) ->
          {results, new_state}

        {results, %State{} = new_state} ->
          {List.wrap(results), new_state}
      end
    rescue
      # Same native-call backstop as the `:call` opcode dispatch: ferry the
      # iterator-call's entry state out on the exception so a native iterator
      # raise (e.g. `utf8.codes`, `next`) keeps the current frame's pre-loop
      # heap mutations. Innermost annotation wins — a state-bearing inner
      # raise still takes precedence.
      e -> reraise annotate_frame_state(Position.place(e, line, proto.source), state), __STACKTRACE__
    after
      restore_position(prev_pos)
    end
  end

  defp call_value(nil, _args, proto, state, line, _hops) do
    raise TypeError,
      value: "attempt to call a nil value",
      source: proto.source,
      call_stack: state.call_stack,
      line: line,
      error_kind: :call_nil,
      value_type: nil,
      state: state
  end

  defp call_value(_other, _args, _proto, state, _line, hops) when hops >= @metamethod_chain_limit,
    do: raise_call_chain_too_long(state)

  defp call_value(other, args, proto, state, line, hops) do
    case lookup_metamethod(other, "__call", state) do
      nil ->
        raise TypeError,
          value: "attempt to call a #{Value.type_name(other)} value",
          source: proto.source,
          call_stack: state.call_stack,
          line: line,
          error_kind: :call_non_function,
          value_type: value_type(other),
          state: state

      call_mm ->
        call_value(call_mm, [other | args], proto, state, line, hops + 1)
    end
  end

  # `..` on two strings, charged to the budget before the result is built, at
  # the rate of `Lua.VM.Limits.charge_built!/3`. A result under 64 bytes is free.
  #
  # The charge is stamped into the struct at once, because an error or a
  # metamethod before the next tick would otherwise forget it. The exception is
  # `stamp_charge/4`. Each branch ends in its own tail call: code shared after
  # the `cond` would cost every concatenation a stack frame.
  @compile {:inline, concat_strings: 12}
  defp concat_strings(dest, left, right, rest, regs, upvalues, proto, state, cont, frames, line, instruction_count) do
    size = byte_size(left) + byte_size(right)
    # One match, so that the struct is searched once.
    %{max_instructions: max, max_string_bytes: max_bytes, deadline: deadline, instruction_count: recorded} = state

    cond do
      size > max_bytes ->
        raise RuntimeError,
          value: "resulting string too large",
          position: Position.at(line, proto.source),
          state: state

      size < 64 or max == :infinity ->
        regs = put_elem(regs, dest, left <> right)
        do_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)

      deadline == :infinity and recorded <= instruction_count and instruction_count + div(size, 16) < max ->
        instruction_count = instruction_count + div(size, 16)
        state = stamp_charge(state, instruction_count, rest, cont)
        regs = put_elem(regs, dest, left <> right)
        do_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)

      true ->
        instruction_count = Limits.charge_built!(state, instruction_count, size)
        state = stamp_tally(state, instruction_count)
        regs = put_elem(regs, dest, left <> right)
        do_execute(rest, regs, upvalues, proto, state, cont, frames, line, instruction_count)
    end
  end

  # ── Coerce a value to string for concatenation ─────────────────────────────

  defp concat_coerce(value, _line, _source, _state) when is_binary(value), do: value
  defp concat_coerce(value, _line, _source, _state) when is_integer(value), do: Integer.to_string(value)
  defp concat_coerce(value, _line, _source, _state) when is_float(value), do: Value.to_string(value)

  defp concat_coerce(value, _line, _source, _state) when is_special(value), do: Value.to_string(value)

  defp concat_coerce(value, line, source, state) do
    raise TypeError,
      value: "attempt to concatenate a #{Value.type_name(value)} value",
      line: line,
      source: source,
      error_kind: :concatenate_type_error,
      value_type: value_type(value),
      state: state
  end

  # A `..` that ends the body of a numeric `for`, followed at most by the move
  # that stores its result, needs no stamp of its own: nothing before the next
  # pass can fail or read the tally. That pass ticks, which writes the struct
  # anyway, and leaving the loop stamps it. So `s = s .. x` in a loop rebuilds
  # the struct once a pass, not twice.
  @compile {:inline, stamp_charge: 4}
  defp stamp_charge(state, _instruction_count, [], [{:cps_numeric_for, _, _, _, _, _} | _]), do: state
  defp stamp_charge(state, _instruction_count, [{:move, _, _}], [{:cps_numeric_for, _, _, _, _, _} | _]), do: state

  defp stamp_charge(state, instruction_count, _rest, _cont), do: %{state | instruction_count: instruction_count}

  # `..` builds a new binary on every step. A doubling loop (`s = s .. s`)
  # reaches sizes where a single concat allocates more than the heap limit
  # in one BIF call — faster than the GC-time `max_heap_size` check can
  # react. Guard the size deterministically here, matching the Layer A
  # stdlib checks, so the loop fails with a catchable error long before it
  # threatens the host. `byte_size/1` is O(1) and the ceiling is a struct
  # field read (`state.max_string_bytes`, settable via `Lua.new/1`), so
  # this stays cheap on the hot path. The state is threaded through so the
  # over-limit raise carries the raise-time snapshot for protected unwinds.
  @compile {:inline, concat_checked: 5}
  defp concat_checked(left, right, %{max_string_bytes: max}, _line, _source)
       when byte_size(left) + byte_size(right) <= max do
    left <> right
  end

  defp concat_checked(_left, _right, state, line, source) do
    raise RuntimeError, value: "resulting string too large", position: Position.at(line, source), state: state
  end

  # ── Metamethod support ─────────────────────────────────────────────────────

  defp get_metatable({:tref, id}, state) do
    table = table_value(state, id)
    table.metatable
  end

  defp get_metatable(value, state) when is_binary(value) do
    Map.get(state.metatables, "string")
  end

  # A file handle is the one userdata with methods.
  defp get_metatable({:udref, id}, %{userdata: userdata, metatables: metatables}) do
    case userdata do
      %{^id => %Lua.VM.FileHandle{}} -> Map.get(metatables, "FILE*")
      _ -> nil
    end
  end

  defp get_metatable(_value, _state), do: nil

  defp index_value({:tref, _} = tref, key, state, line, source, _name_hint) do
    table_index(tref, key, state, 0, line, source)
  rescue
    e in [RuntimeError, TypeError] -> reraise Position.operator(e, line, source), __STACKTRACE__
  end

  defp index_value(value, key, state, line, source, name_hint) do
    case get_metatable(value, state) do
      nil ->
        raise_index_type_error(value, line, source, name_hint, state)

      {:tref, mt_id} ->
        mt = table_value(state, mt_id)

        case Map.get(mt.data, "__index") do
          nil ->
            raise_index_type_error(value, line, source, name_hint, state)

          {:tref, _} = idx_tbl ->
            index_value(idx_tbl, key, state, line, source, name_hint)

          func when is_tuple(func) ->
            {results, state} = call_from_script(func, [value, key], state, source, line)
            {List.first(results), state}

          other ->
            index_through(other, key, state, 1, line, source)
        end
    end
  end

  # An `__index` that is neither a table nor a function is indexed itself, so a
  # string there looks the key up through the string metatable. `depth` counts
  # the hops, which a metatable set on such a value can make endless.
  defp index_through(value, key, state, depth, line, source) do
    if depth >= @metamethod_chain_limit do
      raise RuntimeError,
        value: "'__index' chain too long; possible loop",
        position: Position.at(line, source) || :operator,
        state: state
    end

    index =
      case get_metatable(value, state) do
        nil -> nil
        {:tref, mt_id} -> Map.get(table_value(state, mt_id).data, "__index")
      end

    case index do
      nil ->
        raise_index_type_error(value, line, source, nil, state)

      {:tref, _} = index_table ->
        table_index(index_table, key, state, depth, line, source)

      func when is_tuple(func) ->
        {results, state} = call_from_script(func, [value, key], state)
        {List.first(results), state}

      other ->
        index_through(other, key, state, depth + 1, line, source)
    end
  end

  # Builds (does not raise) the `Lua.VM.TypeError` for an attempt to call a
  # non-callable value, matching the wording the `:call` opcode raises inside
  # the VM.
  #
  # Used by the programmatic `Lua.call_function/3` boundary, which resolves a
  # name to a value itself and must report an uncallable value with the same
  # `attempt to call a <type> value (<namewhat> '<name>')` phrasing, structured
  # `:error_kind`, and suggestion the in-Lua path produces. Returned as a struct
  # (not raised) so `Lua.call_function/3` can hand it to its protected-call
  # boundary while `Lua.call_function!/3` re-raises it for the rich render.
  #
  # `name_hint` is a `format_target_hint/1` tag (e.g. `{:global, "bar"}`) or
  # `nil` when no name is known.
  @doc false
  @spec call_type_error(term(), term(), State.t()) :: TypeError.t()
  def call_type_error(value, name_hint, %State{} = state) do
    {error_kind, value_type} =
      case value do
        nil -> {:call_nil, nil}
        other -> {:call_non_function, value_type(other)}
      end

    TypeError.exception(
      value: "attempt to call a #{Value.type_name(value)} value" <> format_target_hint(name_hint),
      call_stack: state.call_stack,
      error_kind: error_kind,
      value_type: value_type,
      state: state
    )
  end

  defp raise_index_type_error(value, line, source, name_hint, state) do
    # Built as a struct: a script can catch this in a loop, and
    # `TypeError.exception/1` looks up each option in turn.
    {current_line, current_source} = current_position()

    raise %TypeError{
      value: "attempt to index a #{Value.type_name(value)} value" <> format_target_hint(name_hint),
      line: line || current_line,
      source: source || current_source,
      call_stack: [],
      position: Position.at(line, source) || :operator,
      error_kind: :index_non_table,
      value_type: value_type(value),
      state: state
    }
  end

  # Formats a `name_hint` tagged-tuple (or `nil`) as the
  # " (global 'foo')"-style suffix appended to call/index error messages.
  # Mirrors PUC-Lua's per-instruction debug name recovery, but resolved at
  # compile time and threaded through on the relevant bytecode ops.
  defp format_target_hint(nil), do: ""
  defp format_target_hint({:global, name}), do: " (global '#{name}')"
  defp format_target_hint({:local, name}), do: " (local '#{name}')"
  defp format_target_hint({:upvalue, name}), do: " (upvalue '#{name}')"
  defp format_target_hint({:field, name}), do: " (field '#{name}')"
  defp format_target_hint({:method, name}), do: " (method '#{name}')"
  defp format_target_hint({:field, name, nil}), do: " (field '#{name}')"
  defp format_target_hint({:method, name, nil}), do: " (method '#{name}')"
  defp format_target_hint({:field, name, receiver}), do: " (field '#{name}' on #{format_receiver(receiver)})"
  defp format_target_hint({:method, name, receiver}), do: " (method '#{name}' on #{format_receiver(receiver)})"

  defp format_receiver({:global, name}), do: "global '#{name}'"
  defp format_receiver({:local, name}), do: "local '#{name}'"
  defp format_receiver({:upvalue, name}), do: "upvalue '#{name}'"
  defp format_receiver({:field, name}), do: "field '#{name}'"
  defp format_receiver({:field, name, _}), do: "field '#{name}'"
  defp format_receiver({:method, name}), do: "method '#{name}'"
  defp format_receiver({:method, name, _}), do: "method '#{name}'"

  defp hint_name(nil), do: nil
  defp hint_name(hint) when is_tuple(hint), do: elem(hint, 1)

  # Maps a call-site `name_hint` tag to the Lua 5.3 `namewhat` string reported
  # by `debug.getinfo(level, "n")`. The hint is recovered at compile time from
  # the caller's instruction, mirroring PUC-Lua's `getfuncname` classification.
  defp hint_namewhat(nil), do: ""
  defp hint_namewhat({:global, _}), do: "global"
  defp hint_namewhat({:local, _}), do: "local"
  defp hint_namewhat({:upvalue, _}), do: "upvalue"
  defp hint_namewhat({:field, _, _}), do: "field"
  defp hint_namewhat({:method, _, _}), do: "method"
  defp hint_namewhat(_), do: ""

  @doc """
  Reads `t[key]` honoring the `__index` metamethod chain.

  Returns `{value, state}`. Raises `RuntimeError` if the `__index` chain
  exceeds `@metamethod_chain_limit` to guard against cyclic metatables.

  Public so that stdlib functions (e.g. `table.concat`, `table.sort`) can
  perform metamethod-aware reads without duplicating dispatch logic.
  """
  @spec table_index({:tref, non_neg_integer()}, term(), State.t()) :: {term(), State.t()}
  def table_index({:tref, _} = tref, key, state) do
    table_index(tref, key, state, 0, nil, nil)
  end

  def table_index(value, key, state), do: index_through(value, key, state, 0, nil, nil)

  # `line` and `source` are where the script indexed, nil for a library's read.
  defp table_index({:tref, id}, key, state, depth, line, source) do
    state = charge_hops(state, depth)

    if depth >= @metamethod_chain_limit do
      raise RuntimeError, value: "'__index' chain too long; possible loop", position: :operator, state: state
    end

    table = table_value(state, id)

    case Table.get(table, key) do
      nil ->
        case table.metatable do
          nil ->
            {nil, state}

          {:tref, mt_id} ->
            mt = table_value(state, mt_id)

            case Map.get(mt.data, "__index") do
              nil ->
                {nil, state}

              {:tref, _} = index_table ->
                table_index(index_table, key, state, depth + 1, line, source)

              func when is_tuple(func) ->
                {results, state} = call_from_script(func, [{:tref, id}, key], state, source, line)
                {List.first(results), state}

              other ->
                index_through(other, key, state, depth + 1, nil, nil)
            end
        end

      v ->
        {v, state}
    end
  end

  # Following `__index` and `__newindex` tables is native work of one unit per
  # hop, charged in whole instructions so that a short chain costs nothing.
  @compile {:inline, charge_hops: 2}
  defp charge_hops(state, depth) when depth > 0 and rem(depth, @hops_per_charge) == 0,
    do: Limits.charge!(state, @hops_per_charge)

  defp charge_hops(state, _depth), do: state

  @doc false
  # Lua 5.3 §2.1: any value except nil and NaN may be a key; both are refused
  # at the point of the raw store ("table index is nil" / "table index is NaN").
  @spec put_checked(Table.t(), term(), term(), State.t()) :: Table.t()
  def put_checked(_table, key, _value, state) when key == nil or key == :nan do
    raise RuntimeError, value: bad_key_message(key), position: :operator, state: state
  end

  def put_checked(table, key, value, _state), do: Table.put(table, key, value)

  defp bad_key_message(nil), do: "table index is nil"
  defp bad_key_message(:nan), do: "table index is NaN"

  # `table_newindex/4` for a write made by an instruction.
  defp newindex_at(tref, key, value, state, line, source) do
    table_newindex(tref, key, value, state, 0, line, source)
  rescue
    e in [RuntimeError, TypeError] -> reraise Position.operator(e, line, source), __STACKTRACE__
  end

  @doc """
  Writes `t[key] = value` honoring the `__newindex` metamethod chain.

  Returns the updated state. Raises `RuntimeError` if the `__newindex`
  chain exceeds `@metamethod_chain_limit`.

  Public so that stdlib functions (e.g. `table.insert`, `table.sort`) can
  perform metamethod-aware writes without duplicating dispatch logic.
  """
  @spec table_newindex({:tref, non_neg_integer()}, term(), term(), State.t()) :: State.t()
  def table_newindex({:tref, _} = tref, key, value, state) do
    table_newindex(tref, key, value, state, 0, nil, nil)
  end

  # `line` and `source` are where the script wrote, nil for a library's write.
  defp table_newindex({:tref, id}, key, value, state, depth, line, source) do
    state = charge_hops(state, depth)

    if depth >= @metamethod_chain_limit do
      raise RuntimeError, value: "'__newindex' chain too long; possible loop", position: :operator, state: state
    end

    table = table_value(state, id)
    # Only a raw store (no `__newindex` takes the write) rejects a nil or NaN key.
    table_newindex_raw(table, id, key, value, state, depth, line, source)
  end

  defp table_newindex_raw(table, id, key, value, state, depth, line, source) do
    # Fast path: no metatable means no `__newindex` to consult and no need
    # to look up the key first to decide whether the metamethod applies.
    # This is the overwhelmingly common case for plain tables and benchmarks
    # like `t[i] = ...` in a tight loop. Skips a `has_data?` lookup and the
    # nested case scrutiny.
    case table.metatable do
      nil ->
        updated = put_checked(table, key, value, state)
        store_table(state, id, updated)

      {:tref, mt_id} ->
        if Table.has_key?(table, key) do
          updated = put_checked(table, key, value, state)
          store_table(state, id, updated)
        else
          mt = table_value(state, mt_id)

          case Map.get(mt.data, "__newindex") do
            nil ->
              updated = put_checked(table, key, value, state)
              store_table(state, id, updated)

            {:tref, _} = newindex_table ->
              table_newindex(newindex_table, key, value, state, depth + 1, line, source)

            func when is_tuple(func) ->
              {_results, state} = call_from_script(func, [{:tref, id}, key, value], state, source, line)
              state

            other ->
              raise_index_type_error(other, nil, nil, nil, state)
          end
        end
    end
  end

  @doc """
  Returns the integer length of `tref`, honoring `__len`.

  When `__len` is defined the metamethod is invoked and its result is
  coerced to an integer. Otherwise falls back to `Value.sequence_length/1`.

  Returns `{integer_length, state}`. Raises `TypeError` when `__len`
  returns a value that cannot be coerced to an integer (matching
  `ltablib.c`'s `aux_getn`/`luaL_len` semantics for the `table` library).
  """
  @spec table_length({:tref, non_neg_integer()}, State.t()) ::
          {integer(), State.t()}
  def table_length({:tref, _} = tref, state) do
    {raw, state} =
      try_unary_metamethod("__len", tref, state, fn ->
        {:tref, id} = tref
        table = table_value(state, id)
        Table.length(table)
      end)

    case raw do
      n when is_integer(n) ->
        {n, state}

      n when is_float(n) ->
        if Float.floor(n) == n and n >= -9_223_372_036_854_775_808.0 and n <= 9_223_372_036_854_775_807.0 do
          {trunc(n), state}
        else
          raise TypeError,
            value: "object length is not an integer",
            error_kind: :length_not_integer,
            value_type: :number,
            state: state
        end

      _ ->
        raise TypeError,
          value: "object length is not an integer",
          error_kind: :length_not_integer,
          value_type: value_type(raw),
          state: state
    end
  end

  defp try_binary_metamethod(metamethod_name, a, b, state, default_fn) do
    metamethod =
      lookup_metamethod(a, metamethod_name, state) ||
        lookup_metamethod(b, metamethod_name, state)

    invoke_metamethod(metamethod, [a, b], state, default_fn)
  end

  # a < b on operands that are not both numbers or both strings. Also the
  # order `table.sort` uses when it has no comparator.
  @doc false
  @spec compare_lt(term(), term(), State.t(), non_neg_integer() | nil, binary() | nil) :: {boolean(), State.t()}
  def compare_lt(a, b, state, line \\ nil, source \\ nil) do
    metamethod = lookup_metamethod(a, "__lt", state) || lookup_metamethod(b, "__lt", state)

    invoke_comparison_metamethod(metamethod, [a, b], state, fn -> safe_compare_lt(a, b, line, source, state) end)
  end

  # Lua 5.3 §3.4.4: a <= b is dispatched to __le when present on either
  # operand. If neither operand has __le, the operation falls back to
  # `not (b < a)` — i.e. it consults __lt with the operands swapped and
  # negates the result. Only when neither metamethod is defined does it
  # fall through to the primitive comparison (which raises on
  # incompatible types).
  defp compare_le(a, b, state, line, source) do
    case lookup_metamethod(a, "__le", state) || lookup_metamethod(b, "__le", state) do
      nil ->
        case lookup_metamethod(b, "__lt", state) || lookup_metamethod(a, "__lt", state) do
          nil ->
            {safe_compare_le(a, b, line, source, state), state}

          lt ->
            {lt_result, new_state} =
              invoke_comparison_metamethod(lt, [b, a], state, fn -> safe_compare_lt(b, a, line, source, state) end)

            {not lt_result, new_state}
        end

      le ->
        invoke_comparison_metamethod(le, [a, b], state, fn -> safe_compare_le(a, b, line, source, state) end)
    end
  end

  defp lookup_metamethod(value, name, state) do
    case get_metatable(value, state) do
      nil -> nil
      {:tref, mt_id} -> Map.get(table_value(state, mt_id).data, name)
    end
  end

  # Lua 5.3 §3.4.7: the length of a string is its byte count; a `__len` on the
  # string metatable is never consulted.
  defp try_length(value, state, default_fn) when is_binary(value), do: {default_fn.(), state}
  defp try_length(value, state, default_fn), do: try_unary_metamethod("__len", value, state, default_fn)

  # As in PUC-Lua, a unary metamethod receives its operand twice.
  defp try_unary_metamethod(metamethod_name, a, state, default_fn) do
    metamethod = lookup_metamethod(a, metamethod_name, state)
    invoke_metamethod(metamethod, [a, a], state, default_fn)
  end

  # Per Lua 5.3 §3.4.4, __eq is only consulted when both operands have the
  # same primitive type and rawequal returns false. Lua looks at the first
  # operand's __eq, falling back to the second operand's. The two metamethods
  # do *not* need to be the same function (that was Lua 5.1 behaviour).
  defp try_equality_metamethod(a, b, state, default_fn) do
    if eq_metamethod_eligible?(a, b) do
      case lookup_metamethod(a, "__eq", state) do
        nil ->
          case lookup_metamethod(b, "__eq", state) do
            nil -> {default_fn.(), state}
            eq -> invoke_comparison_metamethod(eq, [a, b], state, default_fn)
          end

        eq ->
          invoke_comparison_metamethod(eq, [a, b], state, default_fn)
      end
    else
      {default_fn.(), state}
    end
  end

  defp eq_metamethod_eligible?({:tref, _}, {:tref, _}), do: true
  defp eq_metamethod_eligible?(_, _), do: false

  # Lua 5.3 §2.4: the result of __eq, __lt and __le is converted to a boolean.
  defp invoke_comparison_metamethod(metamethod, args, state, default_fn) do
    {result, new_state} = invoke_metamethod(metamethod, args, state, default_fn)
    {Value.truthy?(result), new_state}
  end

  # Invokes a metamethod (native or Lua closure) with the given args, falling
  # back to default_fn when the metamethod is missing or unsupported. Delegates
  # to call_function/3 so vararg metamethods receive operands through proto
  # varargs rather than being silently dropped.
  defp invoke_metamethod(metamethod, args, state, default_fn) do
    case metamethod do
      nil ->
        {default_fn.(), state}

      {:native_func, _} = func ->
        {results, new_state} = call_from_script(func, args, state)
        {List.first(results), new_state}

      {:lua_closure, _, _} = func ->
        {results, new_state} = call_from_script(func, args, state)
        {List.first(results), new_state}

      {:compiled_closure, _, _} = func ->
        {results, new_state} = call_from_script(func, args, state)
        {List.first(results), new_state}

      _ ->
        {default_fn.(), state}
    end
  end

  # ── Type-safe arithmetic ───────────────────────────────────────────────────

  # Arithmetic helpers take `(line, source)` so the raise site can pin the
  # error to the source position of the offending opcode. The args are
  # passed verbatim from the executor's threaded `line` and `proto.source`,
  # so they cost nothing on the success path beyond two register reads.

  defp safe_add(a, b, line, source, hint_a, hint_b, state) do
    na = number_or_arith_raise!(a, line, source, hint_a, state)
    nb = number_or_arith_raise!(b, line, source, hint_b, state)
    na |> Special.add(nb) |> narrow_if_integer()
  end

  defp safe_subtract(a, b, line, source, hint_a, hint_b, state) do
    na = number_or_arith_raise!(a, line, source, hint_a, state)
    nb = number_or_arith_raise!(b, line, source, hint_b, state)
    na |> Special.sub(nb) |> narrow_if_integer()
  end

  defp safe_multiply(a, b, line, source, hint_a, hint_b, state) do
    na = number_or_arith_raise!(a, line, source, hint_a, state)
    nb = number_or_arith_raise!(b, line, source, hint_b, state)
    na |> Special.mul(nb) |> narrow_if_integer()
  end

  # Coerce a value to a number, or raise an arithmetic type error pointing
  # at the failing operand. Per-operand hint lets the error suffix point
  # to the originating variable / field (PUC-Lua mirrors this via debug
  # info; we resolve at compile time and thread the hint through the
  # instruction tuple).
  defp number_or_arith_raise!(v, line, source, hint, state) do
    case to_number(v) do
      {:ok, n} -> n
      {:error, val} -> raise_arith_type_error(val, line, source, hint, state)
    end
  end

  defp raise_arith_type_error(val, line, source, hint, state) do
    raise TypeError,
      value:
        "attempt to perform arithmetic on a #{Value.type_name(val)} value" <>
          format_target_hint(hint),
      line: line,
      source: source,
      error_kind: :arithmetic_on_non_number,
      value_type: value_type(val),
      state: state
  end

  # Lua 5.3 §3.4.1: `/` is always float division and never raises. Division by
  # zero gives `:inf`, `:neg_inf` or `:nan`, see `Lua.VM.Special`.
  defp safe_divide(a, b, line, source, hint_a, hint_b, state) do
    na = number_or_arith_raise!(a, line, source, hint_a, state)
    nb = number_or_arith_raise!(b, line, source, hint_b, state)
    Special.div(na, nb)
  end

  # Lua 5.3 §3.4.1: floor division of floats is `floor(a/b)`, infinities and NaN
  # included. Only an integer `//` integer with a zero divisor raises, since
  # that is integer division. PUC-Lua reports it as "attempt to divide by zero".
  defp safe_floor_divide(a, b, line, source, hint_a, hint_b, state) do
    na = number_or_arith_raise!(a, line, source, hint_a, state)
    nb = number_or_arith_raise!(b, line, source, hint_b, state)

    cond do
      not (is_integer(na) and is_integer(nb)) ->
        Special.floor_div(na, nb)

      nb == 0 ->
        raise RuntimeError,
          value: "attempt to divide by zero",
          line: line,
          source: source,
          position: Position.at(line, source),
          state: state

      true ->
        Numeric.to_signed_int64(lua_idiv(na, nb))
    end
  end

  # Lua 5.3 §3.4.1: the remainder of the division that rounds the quotient down.
  # Floats go to `Special.mod/2`. Only an integer `%` integer with a zero divisor
  # raises; PUC-Lua reports it as `'n%0'`.
  defp safe_modulo(a, b, line, source, hint_a, hint_b, state) do
    na = number_or_arith_raise!(a, line, source, hint_a, state)
    nb = number_or_arith_raise!(b, line, source, hint_b, state)

    cond do
      not (is_integer(na) and is_integer(nb)) ->
        Special.mod(na, nb)

      nb == 0 ->
        raise RuntimeError,
          value: "attempt to perform 'n%0'",
          line: line,
          source: source,
          position: Position.at(line, source),
          state: state

      true ->
        Numeric.to_signed_int64(na - lua_idiv(na, nb) * nb)
    end
  end

  defp lua_idiv(a, b) do
    q = div(a, b)
    r = rem(a, b)
    if r != 0 and Bitwise.bxor(r, b) < 0, do: q - 1, else: q
  end

  defp safe_power(a, b, line, source, hint_a, hint_b, state) do
    na = number_or_arith_raise!(a, line, source, hint_a, state)
    nb = number_or_arith_raise!(b, line, source, hint_b, state)
    Special.pow(na, nb)
  end

  # An ordinary number is negated here, without the calls the other operands need.
  defp safe_negate(a, _line, _source, _hint, _state) when is_number(a), do: narrow_if_integer(-a)

  defp safe_negate(a, line, source, hint, state) do
    case to_number(a) do
      {:ok, na} ->
        na |> Special.neg() |> narrow_if_integer()

      {:error, val} ->
        raise_arith_type_error(val, line, source, hint, state)
    end
  end

  # Narrow integer results to signed 64-bit per Lua 5.3 §3.4.1. Floats are
  # left untouched: IEEE 754 has its own overflow semantics that the spec
  # leaves alone.
  defp narrow_if_integer(n) when is_integer(n), do: Numeric.to_signed_int64(n)
  defp narrow_if_integer(n), do: n

  # ── Equality ───────────────────────────────────────────────────────────────

  # Lua-level value equality. Mirrors Erlang `==` for ordinary values, but
  # honors the IEEE 754 rule that `nan ~= nan` for the `:nan` sentinel
  # produced by `0/0`. See `safe_divide/2` for the rationale.
  defp lua_equal(:nan, _), do: false
  defp lua_equal(_, :nan), do: false
  defp lua_equal(a, b), do: a == b

  # ── Type-safe comparison ───────────────────────────────────────────────────

  defp safe_compare_lt(a, b, line, source, state) do
    cond do
      is_number(a) and is_number(b) ->
        a < b

      is_binary(a) and is_binary(b) ->
        a < b

      is_lua_number(a) and is_lua_number(b) ->
        Special.lt(a, b)

      true ->
        raise_compare_type_error(a, b, line, source, state)
    end
  end

  defp safe_compare_le(a, b, line, source, state) do
    cond do
      is_number(a) and is_number(b) ->
        a <= b

      is_binary(a) and is_binary(b) ->
        a <= b

      is_lua_number(a) and is_lua_number(b) ->
        Special.le(a, b)

      true ->
        raise_compare_type_error(a, b, line, source, state)
    end
  end

  defp raise_compare_type_error(a, b, line, source, state) do
    raise TypeError,
      value: "attempt to compare #{Value.type_name(a)} with #{Value.type_name(b)}",
      line: line,
      source: source,
      error_kind: :compare_incompatible_types,
      value_type: value_type(a),
      state: state
  end

  # ── Number coercion ────────────────────────────────────────────────────────

  defp to_number(v) when is_lua_number(v), do: {:ok, v}

  defp to_number(v) when is_binary(v) do
    case Value.parse_number(v) do
      nil -> {:error, v}
      n -> {:ok, n}
    end
  end

  defp to_number(v), do: {:error, v}

  # ── Numeric-for control coercion ───────────────────────────────────────────

  # Lua 5.3 §3.3.5: a `for` statement converts each of init, limit, step to
  # a number using the same rules as arithmetic operators. Then, if both
  # init and step are integers, the loop runs with integers; otherwise,
  # init is promoted to float (limit stays as whatever number it parsed
  # to — counter/limit comparison works numerically across int/float).
  defp coerce_numeric_for_controls(init, limit, step, state, line, source) do
    init_n = coerce_for_value(init, "'for' initial value must be a number", state, line, source)
    limit_n = coerce_for_value(limit, "'for' limit must be a number", state, line, source)
    step_n = coerce_for_value(step, "'for' step must be a number", state, line, source)

    if is_integer(init_n) and is_integer(step_n) do
      limit_n = if is_special(limit_n), do: Special.for_int_limit(init_n, limit_n, step_n), else: limit_n
      {init_n, limit_n, step_n}
    else
      {Special.to_float(init_n), limit_n, Special.to_float(step_n)}
    end
  end

  defp coerce_for_value(v, _msg, _state, _line, _source) when is_lua_number(v), do: v

  defp coerce_for_value(v, msg, state, line, source) when is_binary(v) do
    case Value.parse_number(v) do
      nil ->
        raise TypeError,
          value: msg,
          line: line,
          source: source,
          error_kind: :for_loop_non_number,
          value_type: :string,
          state: state

      n ->
        n
    end
  end

  defp coerce_for_value(v, msg, state, line, source) do
    raise TypeError,
      value: msg,
      line: line,
      source: source,
      error_kind: :for_loop_non_number,
      value_type: value_type(v),
      state: state
  end

  defp to_integer!(v, _line, _source, _hint, _state) when is_integer(v), do: v

  defp to_integer!(v, line, source, hint, state) when is_float(v), do: float_to_integer!(v, line, source, hint, state)

  # Per Lua 5.3 §3.4.3 a float converts to integer for bitwise ops only when it
  # has an exact integer value. Infinities and NaN never do, so they raise like a
  # fractional float rather than as a non-number type.
  defp to_integer!(v, line, source, hint, state) when is_special(v),
    do: no_integer_representation!(line, source, hint, state)

  defp to_integer!(v, line, source, hint, state) when is_binary(v) do
    case Value.parse_number(v) do
      nil ->
        raise TypeError,
          value:
            "attempt to perform bitwise operation on a string value" <>
              format_target_hint(hint),
          line: line,
          source: source,
          error_kind: :bitwise_on_non_integer,
          value_type: :string,
          state: state

      n when is_integer(n) ->
        n

      n when is_float(n) ->
        float_to_integer!(n, line, source, hint, state)

      _inf ->
        no_integer_representation!(line, source, hint, state)
    end
  end

  defp to_integer!(v, line, source, hint, state) do
    raise TypeError,
      value:
        "attempt to perform bitwise operation on a #{Value.type_name(v)} value" <>
          format_target_hint(hint),
      line: line,
      source: source,
      error_kind: :bitwise_on_non_integer,
      value_type: value_type(v),
      state: state
  end

  # Per Lua 5.3 §3.4.3: a float converts to integer for bitwise ops only if
  # it represents an integer exactly and fits in the signed 64-bit range.
  defp float_to_integer!(f, line, source, hint, state) when is_float(f) do
    truncated = trunc(f)

    if f == truncated * 1.0 and Numeric.signed?(truncated) do
      truncated
    else
      no_integer_representation!(line, source, hint, state)
    end
  end

  defp no_integer_representation!(line, source, hint, state) do
    raise TypeError,
      value: "number has no integer representation" <> format_target_hint(hint),
      line: line,
      source: source,
      error_kind: :bitwise_on_non_integer,
      value_type: :number,
      state: state
  end

  # ── Lua 5.3 shift semantics ────────────────────────────────────────────────

  defp lua_shift_left(_val, shift) when shift >= 64, do: 0
  defp lua_shift_left(_val, shift) when shift <= -64, do: 0
  defp lua_shift_left(val, shift) when shift < 0, do: lua_shift_right(val, -shift)

  defp lua_shift_left(val, shift) do
    Numeric.to_signed_int64(Bitwise.bsl(val, shift))
  end

  defp lua_shift_right(_val, shift) when shift >= 64, do: 0
  defp lua_shift_right(_val, shift) when shift <= -64, do: 0
  defp lua_shift_right(val, shift) when shift < 0, do: lua_shift_left(val, -shift)

  defp lua_shift_right(val, shift) do
    unsigned_val = Bitwise.band(val, 0xFFFFFFFFFFFFFFFF)
    Numeric.to_signed_int64(Bitwise.bsr(unsigned_val, shift))
  end

  # ── Value type helper ──────────────────────────────────────────────────────

  defp value_type(nil), do: nil
  defp value_type(v) when is_boolean(v), do: :boolean
  defp value_type(v) when is_lua_number(v), do: :number
  defp value_type(v) when is_binary(v), do: :string
  defp value_type({:tref, _}), do: :table
  defp value_type({:lua_closure, _, _}), do: :function
  defp value_type({:compiled_closure, _, _}), do: :function
  defp value_type({:native_func, _}), do: :function
  defp value_type(_), do: :unknown

  # ── Close upvalue cells whose source register is at or above `threshold` ──
  #
  # Lua 5.3 §3.4.10: when a local variable goes out of scope, its upvalue
  # cell (if any closure has captured it) must be closed so subsequent
  # accesses see the final value. Each loop iteration nominally re-binds
  # the loop-variable registers and any locals declared inside the body,
  # so we sweep open_upvalues for entries at or above that threshold.
  #
  # Fast path: the overwhelming majority of loops never produce any open
  # upvalues (no nested closures capture a loop-local), so we short-circuit
  # on the empty map. Previously the `Map.reject` was eating ~8.5% of the
  # table_build benchmark's runtime because it built an iterator and
  # walked the empty map per iteration.
  defp close_open_upvalues_at_or_above(%{open_upvalues: ou} = state, _threshold) when map_size(ou) == 0 do
    state
  end

  defp close_open_upvalues_at_or_above(%{open_upvalues: ou} = state, threshold) do
    %{state | open_upvalues: Map.reject(ou, fn {reg, _} -> reg >= threshold end)}
  end

  # Resolve the `_ENV` value for a chunk's `load_env` instruction: a custom
  # environment lives in upvalue slot 0 when present (a chunk loaded via
  # `load(..., env)`), otherwise default to the global table `_G`.
  defp load_env_value(upvalues, state) when tuple_size(upvalues) > 0 do
    cell_value(state, elem(upvalues, 0))
  end

  defp load_env_value(_upvalues, state), do: State.g_ref(state)

  # ── Call helpers: copy args without allocating an intermediate list ────────
  #
  # `copy_args_to_regs` moves `count` values from `src_regs[src_off..]` into
  # `dst_regs[dst_off..]`. Used when entering a Lua closure: we know the
  # callee's freshly-allocated register tuple and the contiguous slot in the
  # caller's regs where the args live, so we can splice them across without
  # building an args list.
  #
  # `collect_args` walks the same range but produces a list, for the cases
  # that still need one (native function calls, `__call` dispatch, varargs).

  defp copy_args_to_regs(_src_regs, _src_off, dst_regs, _dst_off, 0), do: dst_regs

  defp copy_args_to_regs(src_regs, src_off, dst_regs, dst_off, count) do
    dst_regs = :erlang.setelement(dst_off + 1, dst_regs, :erlang.element(src_off + 1, src_regs))
    copy_args_to_regs(src_regs, src_off + 1, dst_regs, dst_off + 1, count - 1)
  end

  defp collect_args(_regs, _off, 0), do: []

  defp collect_args(regs, off, count) do
    collect_args_rev(regs, off + count - 1, count, [])
  end

  defp collect_args_rev(_regs, _off, 0, acc), do: acc

  defp collect_args_rev(regs, off, count, acc) do
    collect_args_rev(regs, off - 1, count - 1, [:erlang.element(off + 1, regs) | acc])
  end

  # ── Return helpers: write a list of values into a contiguous register range ─

  # Longer runtime-sized lists are spliced in with one tuple rebuild: a
  # `setelement` per value copies the tuple each time, which is quadratic.
  @splice_threshold 32

  defp write_many_to_regs(regs, off, list, count) when count > @splice_threshold do
    {head, tail} = regs |> Tuple.to_list() |> Enum.split(off)
    List.to_tuple(head ++ list ++ Enum.drop(tail, count))
  end

  defp write_many_to_regs(regs, off, list, _count), do: write_list_to_regs(regs, off, list)

  defp write_list_to_regs(regs, _off, []), do: regs

  defp write_list_to_regs(regs, off, [v | rest]) do
    write_list_to_regs(:erlang.setelement(off + 1, regs, v), off + 1, rest)
  end

  # Bounded version: writes at most `n` values, padding missing slots with nil.
  defp write_list_to_regs_n(regs, _off, _list, 0), do: regs

  defp write_list_to_regs_n(regs, off, [], n) do
    write_list_to_regs_n(:erlang.setelement(off + 1, regs, nil), off + 1, [], n - 1)
  end

  defp write_list_to_regs_n(regs, off, [v | rest], n) do
    write_list_to_regs_n(:erlang.setelement(off + 1, regs, v), off + 1, rest, n - 1)
  end
end
