defmodule Lua.VM.Stdlib do
  @moduledoc """
  Standard library functions for the Lua VM.

  Provides essential built-in functions that are available in the global
  scope when the standard library is installed.
  """

  import Lua.VM.Special, only: [is_lua_number: 1]

  alias Lua.Numeral
  alias Lua.VM.ArgumentError
  alias Lua.VM.AssertionError
  alias Lua.VM.Executor
  alias Lua.VM.FileHandle
  alias Lua.VM.GC
  alias Lua.VM.Limits
  alias Lua.VM.ProtectedCall
  alias Lua.VM.RuntimeError
  alias Lua.VM.State
  alias Lua.VM.Stdlib.Args
  alias Lua.VM.Table
  alias Lua.VM.TypeError
  alias Lua.VM.Value

  # Installed in this order: it is the order `pairs(_G)` and
  # `pairs(package.loaded)` report the library tables in.
  # What one call of the `:stdout` function costs, in units of native work: as
  # much as one use of a file.
  @stdout_call_units 256

  @foreign_value_message "the :stdout function raised an error value of another Lua state, " <>
                           "which cannot be used in this one"

  @libraries [
    Lua.VM.Stdlib.String,
    Lua.VM.Stdlib.Math,
    Lua.VM.Stdlib.Table,
    Lua.VM.Stdlib.Utf8,
    Lua.VM.Stdlib.Os,
    Lua.VM.Stdlib.Debug
  ]

  @doc """
  Installs the standard library into the given VM state.
  """
  @spec install(State.t()) :: State.t()
  def install(%State{} = state) do
    {state, loaded} =
      state
      |> State.set_globals(base_globals())
      |> install_package_table()

    @libraries
    |> Enum.reduce(state, &install_library(&2, &1, loaded))
    |> install_unpack_alias()
    |> install_global_g()
  end

  # The base globals, in the iteration order `pairs(_G)` reports them. Seeded
  # in one `_G` update rather than one per name.
  defp base_globals do
    [
      {"type", {:native_func, &lua_type/2}},
      {"tostring", {:native_func, &lua_tostring/2}},
      {"tonumber", {:native_func, &lua_tonumber/2}},
      {"print", {:native_func, &lua_print/2}},
      {"error", {:native_func, &lua_error/2}},
      {"assert", {:native_func, &lua_assert/2}},
      {"pcall", {:native_func, &lua_pcall/2}},
      {"xpcall", {:native_func, &lua_xpcall/2}},
      {"rawget", {:native_func, &lua_rawget/2}},
      {"rawset", {:native_func, &lua_rawset/2}},
      {"rawlen", {:native_func, &lua_rawlen/2}},
      {"rawequal", {:native_func, &lua_rawequal/2}},
      {"next", {:native_func, &lua_next/2}},
      {"pairs", {:native_func, &lua_pairs/2}},
      {"ipairs", {:native_func, &lua_ipairs/2}},
      {"setmetatable", {:native_func, &lua_setmetatable/2}},
      {"getmetatable", {:native_func, &lua_getmetatable/2}},
      {"select", {:native_func, &lua_select/2}},
      {"load", {:native_func, &lua_load/2}},
      {"require", {:native_func, &lua_require/2}},
      {"collectgarbage", {:native_func, &lua_collectgarbage/2}},
      {"dofile", {:native_func, &lua_dofile/2}},
      {"_VERSION", "Lua 5.3"}
    ]
  end

  # Install a stdlib library module and register it in package.loaded.
  #
  # `loaded` is the `package.loaded` tref, resolved once by the caller —
  # rediscovering it per library means re-reading the `package` global and its
  # table for every module installed.
  defp install_library(state, module, loaded) do
    state = module.install(state)
    name = module.lib_name()

    case State.get_global(state, name) do
      {:tref, _} = tref -> cache_in_loaded(state, loaded, name, tref)
      _ -> state
    end
  end

  # Install `_G` and `_ENV` globals.
  #
  # As of Plan A16 (Lua 5.3 `_ENV` semantics), the `_G` table itself is the
  # storage for globals — its `data` map is what `State.set_global/3` and
  # `State.get_global/2` read and write. The `_G` table is allocated by
  # `State.new/0` and its tref is stored in `state.g_ref`.
  #
  # Here we just expose `_G` to Lua code under the names `_G` and `_ENV`.
  # Top-level chunks see `_ENV` as a register holding `_G`; user code can
  # reassign `_ENV` to redirect global access without affecting `_G` itself.
  defp install_global_g(state) do
    g_ref = State.g_ref(state)

    # `_ENV` is exposed alongside `_G` at boot for backwards compatibility with
    # code that references `_ENV` as a global. The compiler binds `_ENV` as a
    # chunk-level local (register 0) at execute time, so this global is mostly
    # for introspection; user-level `_ENV` reassignment goes to that local, not
    # this global.
    State.set_globals(state, [{"_G", g_ref}, {"_ENV", g_ref}])
  end

  # type(v) — returns the type of v as a string
  defp lua_type([value | _], state), do: {[Value.type_name(value)], state}
  defp lua_type([], _state), do: raise(ArgumentError.value_expected("type", 1))

  # tostring(v) — converts a value to its string representation
  defp lua_tostring([value | _], state) do
    {str, state} = value_to_string_with_mt(value, state)
    {[str], state}
  end

  defp lua_tostring([], _state), do: raise(ArgumentError.value_expected("tostring", 1))

  # tonumber(v [, base]) — converts a string to a number
  defp lua_tonumber([], _state), do: raise(ArgumentError.value_expected("tonumber", 1))

  defp lua_tonumber([value | base], state) do
    # Both the value and a base written as a string are scanned.
    state = Limits.charge!(state, parsed_bytes(value) + parsed_bytes(List.first(base)))
    charged_tonumber(value, base, state)
  end

  # Separate from the charge so that a rejected argument stays paid for.
  defp charged_tonumber(value, base, state) do
    {[tonumber(value, base)], state}
  rescue
    e -> reraise Executor.annotate_frame_state(e, state), __STACKTRACE__
  end

  defp parsed_bytes(value) when is_binary(value), do: byte_size(value)
  defp parsed_bytes(_value), do: 0

  defp tonumber(value, []), do: to_number_or_nil(value)
  defp tonumber(value, [nil | _]), do: to_number_or_nil(value)
  # As `luaL_checkinteger` does, a base written as a numeral string is converted.
  defp tonumber(value, [base | _]), do: tonumber_in_base(value, Args.integer!(base, 2, "tonumber"))

  defp to_number_or_nil(value) when is_lua_number(value), do: value
  defp to_number_or_nil(value) when is_binary(value), do: Value.parse_number(value)
  defp to_number_or_nil(_value), do: nil

  defp tonumber_in_base(value, _base) when not is_binary(value),
    do: raise(ArgumentError.type_error("tonumber", 1, "string", Value.type_name(value)))

  defp tonumber_in_base(_value, base) when base not in 2..36,
    do: raise(ArgumentError, function_name: "tonumber", arg_num: 2, details: "base out of range")

  defp tonumber_in_base(value, base), do: parse_in_base(value, base)

  defp parse_in_base(str, base) do
    case Numeral.parse_integer(String.trim(str), base) do
      {:ok, integer} -> integer
      :error -> nil
    end
  end

  # print(...) — prints values separated by tabs, followed by a newline
  defp lua_print(args, state) do
    {strings, _size, state} =
      Enum.reduce(args, {[], -1, state}, fn val, {acc, size, st} ->
        {str, st} = value_to_string_with_mt(val, st)

        # `size` starts at -1 so the tab before every piece but the first is
        # counted; the check runs before the line is assembled.
        size = size + 1 + byte_size(str)
        Limits.check_string_size!(size, st.max_string_bytes, st)
        {[str | acc], size, st}
      end)

    output = strings |> Enum.reverse() |> Enum.intersperse("\t")
    state = Limits.charge!(state, IO.iodata_length(output))

    state = write_output(state, IO.iodata_to_binary([output, "\n"]))

    {[], state}
  end

  @doc false
  # Where everything a script prints goes: to the host's `:stdout` function
  # when it gave one, and else to its stdout.
  def write_output(%{cold: %{stdout: nil}} = state, data) do
    write_stdout(data)
    state
  end

  # A call of the function costs something however little it is given: the host
  # may send a message or write a row for each one. The bytes are charged by the
  # caller, with or without a function.
  #
  # The function was handed no state, so nothing it raises can name anything in
  # this one. The script goes on from the state as it was when it wrote, with the
  # output already charged.
  def write_output(%{cold: %{stdout: fun}} = state, data) do
    state = Limits.charge!(state, @stdout_call_units)

    try do
      fun.(data)
      state
    rescue
      exception ->
        reraise Map.put(ProtectedCall.disown(exception, @foreign_value_message), :__lua_state__, state), __STACKTRACE__
    catch
      kind, reason -> Lua.VM.Files.carry(kind, reason, __STACKTRACE__, state)
    end
  end

  # What reaches the host's stdout.
  #
  # Lua strings are byte strings and a byte-oriented operation can leave
  # bytes that are not valid UTF-8, so what reaches the device depends on what
  # the device can take:
  #
  #   * ASCII-only text is identical on every device and is written as is.
  #   * A latin1 (byte) device takes any bytes unchanged, so the line is
  #     written exactly as Lua would write it.
  #   * A Unicode device cannot take an invalid byte at all (the io protocol
  #     rejects it, and sending it as latin1 makes the device encode it as two
  #     bytes). Valid UTF-8 is written unchanged; each run of invalid bytes
  #     is written as the Latin-1 characters with those byte values, so the
  #     result is deterministic and the valid text around it is untouched.
  #
  # The bytes go out in one request so concurrent writers cannot split them.
  defp write_stdout(line) do
    cond do
      ascii_only?(line) -> IO.write(line)
      byte_device?() -> IO.binwrite(line)
      true -> IO.write(valid_text(line))
    end
  end

  defp ascii_only?(<<>>), do: true
  defp ascii_only?(<<byte, rest::binary>>) when byte < 128, do: ascii_only?(rest)
  defp ascii_only?(_), do: false

  # A device that does not answer (or has no encoding option) is treated as a
  # Unicode text device, the default for stdout, `capture_io` and releases.
  defp byte_device? do
    case :io.getopts() do
      opts when is_list(opts) -> Keyword.get(opts, :encoding) == :latin1
      _ -> false
    end
  end

  defp valid_text(line) do
    line
    |> String.chunk(:valid)
    |> Enum.map(fn chunk ->
      if String.valid?(chunk), do: chunk, else: :unicode.characters_to_binary(chunk, :latin1)
    end)
  end

  # error(message [, level]) — raises a Lua runtime error.
  # The executor stashes the calling source position in the process dict
  # before invoking native callbacks (see `Lua.VM.Executor.execute/5`), so
  # this raise picks up `at <source>:<line>:` automatically. If the function
  # is called outside a Lua execution (or from a context where no line was
  # set), `current_position/0` returns `{nil, nil}` and the message just
  # omits the location.
  #
  # Per Lua 5.3 §6.1 the raised value passes through pcall/xpcall verbatim,
  # and string messages gain a `source:line:` prefix unless `level == 0`.
  # The prefixed view lives in `:lua_value` (Lua-facing only); `:value`
  # stays raw so host rendering is untouched. Levels >= 2 (attribute to the
  # caller's caller) need per-frame lines the call stack does not carry and
  # are treated as level 1 for now.
  defp lua_error([message | rest], state) do
    {line, source} = Executor.current_position()
    level = Args.opt_integer([message | rest], 2, "error", 1)
    state = Limits.charge!(state, frames_walked(level, state))
    {prefix_line, prefix_source} = level_position(script_position(state), {line, source}, level, state)
    prefixed = position_prefixed(message, level, prefix_line, prefix_source)
    state = charge_prefixed(state, message, prefixed)

    raise RuntimeError,
      value: message,
      lua_value: prefixed,
      line: line,
      source: source,
      state: state
  end

  defp lua_error([], state) do
    {line, source} = Executor.current_position()
    raise RuntimeError, value: nil, line: line, source: source, state: state
  end

  # The position of the script's own call of the running library function, or
  # none when a library function called it (`pcall(error, "m")`).
  defp script_position(%{call_floor: {_frames, :native}}), do: {nil, nil}
  defp script_position(_state), do: Executor.current_position()

  # The frame of a level above 2 is reached by walking the ones above it.
  # Whether there is such a frame is known without walking.
  defp frames_walked(level, %{call_floor: {floor, _caller}} = state) do
    skipped = level - 2
    if skipped > 0 and skipped < State.frame_count(state) - floor, do: skipped, else: 0
  end

  # Where the function at `level` is running: 1 is the caller of `error`, 2 is
  # that function's caller, and so on (Lua 5.3 §6.1). A level that reaches a
  # library function or the host has no position. One that goes past a
  # metamethod, whose caller's line is not known, keeps the line of `error`.
  #
  # A library function called `error` (`pcall(error, "m", 2)`): level 1 is that
  # function, and level 2 is the line which called it.
  defp level_position({nil, _}, current, 2, _state), do: current
  defp level_position({nil, _}, _current, _level, _state), do: {nil, nil}

  defp level_position(position, _current, level, _state) when level < 2, do: position

  defp level_position(_position, current, level, %{call_stack: stack, call_floor: {floor, caller}} = state) do
    skipped = level - 2
    above = State.frame_count(state) - floor

    cond do
      skipped < above ->
        [frame | _] = Enum.drop(stack, skipped)
        frame_position(frame, current)

      # The frames end at a function which something other than a script line
      # called: see `State.call_floor`.
      skipped == above and caller == :library ->
        {nil, nil}

      skipped == above and is_tuple(caller) ->
        caller

      caller != :none and skipped <= State.frame_count(state) + 1 ->
        current

      true ->
        {nil, nil}
    end
  end

  # A chunk compiled by an earlier version has no line for its calls.
  defp frame_position(frame, current) do
    case Executor.frame_line(frame) do
      0 -> current
      line -> {line, Executor.frame_source(frame)}
    end
  end

  # §6.1 position prefix: only string messages, only when `level ~= 0`, and
  # only when the executor recorded a usable position. A `{nil, _}` position
  # (native call inside a compiled closure — the dispatcher does not plumb
  # per-call lines yet) omits the prefix rather than emit a wrong line.
  defp position_prefixed(message, level, line, source)
       when is_binary(message) and level != 0 and is_integer(line) and is_binary(source) do
    "#{source}:#{line}: #{message}"
  end

  defp position_prefixed(message, _level, _line, _source), do: message

  # Adding the prefix copies the message.
  defp charge_prefixed(state, message, message), do: state
  defp charge_prefixed(state, _message, prefixed), do: Limits.charge!(state, byte_size(prefixed))

  # assert(v [, message]) — raises if v is falsy
  defp lua_assert([value | rest], state) do
    if value == nil or value == false do
      message =
        case rest do
          [msg | _] -> msg
          [] -> "assertion failed!"
        end

      {line, source} = Executor.current_position()
      {prefix_line, prefix_source} = script_position(state)
      prefixed = position_prefixed(message, 1, prefix_line, prefix_source)
      state = charge_prefixed(state, message, prefixed)

      raise AssertionError, value: message, lua_value: prefixed, line: line, source: source, state: state
    else
      {[value | rest], state}
    end
  end

  defp lua_assert([], _state), do: raise(ArgumentError.value_expected("assert", 1))

  # pcall(f [, arg1, ...]) — calls function in protected mode
  # Returns true, result(s) on success or false, error_message on error.
  # The trapped error unwinds control state only: heap effects the callee
  # made before raising are kept via the exception's state snapshot
  # (Lua 5.3 §2.3) — see `Lua.VM.ProtectedCall.unwind/2`.
  defp lua_pcall([func | args], state) do
    {results, state} = Executor.call_function(func, args, state)
    {[true | results], state}
  rescue
    exception ->
      state = ProtectedCall.unwind(state, exception)
      value = ProtectedCall.resolvable(ProtectedCall.caught_value(exception), state)
      {value, state} = charge_message(state, exception, value)
      {[false, value], state}
  end

  defp lua_pcall([], state), do: {[false, "bad argument #1 to 'pcall' (value expected)"], state}

  # xpcall(f, msgh [, arg1, ...]) — calls function with message handler
  # Returns true, result(s) on success or false, handler_result on error.
  # Like pcall, heap effects made before the error are kept; the message
  # handler runs against that recovered state so it observes them
  # (reference Lua invokes the handler before the stack unwinds, with the
  # heap intact).
  defp lua_xpcall([func, handler | args], state) do
    check_message_handler!(handler, state)
    protected_xpcall(func, handler, args, state)
  end

  defp lua_xpcall(_, state), do: {[false, "bad argument to 'xpcall'"], state}

  # Refused before `f` runs: an error from `f` would otherwise be lost to the
  # failure to call the handler with it.
  defp check_message_handler!({kind, _, _}, _state) when kind in [:lua_closure, :compiled_closure], do: :ok
  defp check_message_handler!({:native_func, _}, _state), do: :ok

  defp check_message_handler!({:tref, id} = handler, state) do
    if metafield(state, id, "__call") == nil, do: not_a_message_handler!(handler)
  end

  defp check_message_handler!(handler, _state), do: not_a_message_handler!(handler)

  defp not_a_message_handler!(handler),
    do: raise(ArgumentError.type_error("xpcall", 2, "function", Value.type_name(handler)))

  defp protected_xpcall(func, handler, args, state) do
    {results, state} = Executor.call_function(func, args, state)
    {[true | results], state}
  rescue
    exception ->
      state = ProtectedCall.unwind(state, exception)
      value = ProtectedCall.resolvable(ProtectedCall.caught_value(exception), state)
      {value, state} = charge_message(state, exception, value)
      run_xpcall_handler(handler, value, state)
  end

  # A type or argument error builds its message from names the script chose,
  # anew at every raise, so a long one a script catches is charged. A message
  # from `error()` is the script's own string. A charge that spends the rest of
  # the budget is caught here, so that error is the one the protected call
  # returns rather than one that escapes it.
  defp charge_message(state, %module{}, message) when module in [TypeError, ArgumentError] and byte_size(message) > 256 do
    {message, Limits.charge!(state, byte_size(message))}
  rescue
    exception ->
      state = ProtectedCall.unwind(state, exception)
      {ProtectedCall.resolvable(ProtectedCall.caught_value(exception), state), state}
  end

  defp charge_message(state, _exception, message), do: {message, state}

  # The handler's first result is the error value. An error raised by the
  # handler itself ends as PUC-Lua's does, keeping the heap effects made before
  # it. A spent budget or deadline is the host's stop, and keeps its message.
  defp run_xpcall_handler(handler, error_msg, state) do
    {handler_results, state} = Executor.call_function(handler, [error_msg], state)
    {[false, List.first(handler_results)], state}
  rescue
    e ->
      # `caught_value/1`, not `error_value/1`: the handler may call a host
      # function, which can raise any exception.
      message =
        case ProtectedCall.caught_value(e) do
          limit when limit in ["instruction budget exceeded", "deadline exceeded"] -> limit
          _ -> "error in error handling"
        end

      {[false, message], ProtectedCall.unwind(state, e)}
  end

  # rawget(table, key) — get without metamethods
  defp lua_rawget([{:tref, id}, key | _], state) do
    table = State.fetch_table!(state, id)
    {[Table.get(table, key)], state}
  end

  defp lua_rawget(args, _state), do: raise(table_argument_error("rawget", args))

  # rawset(table, key, value) — set without metamethods
  defp lua_rawset([{:tref, _} = tref, key, value | _], state) do
    state =
      State.update_table(state, tref, fn table -> Executor.put_checked(table, key, value, state) end)

    {[tref], state}
  end

  defp lua_rawset(args, _state), do: raise(table_argument_error("rawset", args))

  defp table_argument_error(function_name, []), do: Args.type_error!(:no_value, 1, function_name, "table")

  defp table_argument_error(function_name, [{:tref, _} | _] = too_few_args),
    do: missing_argument_error(function_name, too_few_args)

  defp table_argument_error(function_name, [non_table | _]),
    do: ArgumentError.type_error(function_name, 1, "table", Value.type_name(non_table))

  defp missing_argument_error(function_name, given_args),
    do: ArgumentError.value_expected(function_name, length(given_args) + 1)

  # rawlen(v) — length without metamethods.
  #
  # Lua 5.3 reference: rawlen requires a table or string argument and
  # raises "table or string expected" otherwise. The previous
  # implementation silently returned 0 for non-table, non-string
  # values, which broke `pcall(rawlen, ...)` patterns in events.lua.
  defp lua_rawlen([{:tref, id} | _], state) do
    table = State.fetch_table!(state, id)
    {[Table.length(table)], state}
  end

  defp lua_rawlen([v | _], state) when is_binary(v) do
    {[byte_size(v)], state}
  end

  defp lua_rawlen([], _state), do: Args.type_error!(:no_value, 1, "rawlen", "table or string")

  defp lua_rawlen([v | _], _state) do
    raise ArgumentError,
      function_name: "rawlen",
      arg_num: 1,
      expected: "table or string",
      got: Value.type_name(v)
  end

  # rawequal(a, b) — equality without metamethods
  defp lua_rawequal([a, b | _], state) do
    # Lua equality without `__eq`: `1` equals `1.0`, and NaN equals nothing.
    # Only numbers compare by value: `==` would also match the `1` and `1.0`
    # inside two different closures.
    equal? = if is_number(a) and is_number(b), do: a == b, else: a === b and a != :nan
    {[equal?], state}
  end

  defp lua_rawequal(args, _state), do: raise(missing_argument_error("rawequal", args))

  # next(table [, key]) — returns next key-value pair after key.
  # Per Lua 5.3 §6.1, when `key` is non-nil and was never a key in the
  # table, raises "invalid key to 'next'". Dead keys (cleared during
  # iteration) are treated as still-iterable so `for k,v in pairs(t)`
  # loops that nil out their keys mid-traversal complete cleanly.
  defp lua_next([{:tref, id} | rest], state) do
    key = List.first(rest)

    # `State.fetch_table!/2` without the call: this runs on every `pairs` step.
    table =
      case state.tables do
        %{^id => table} -> table
        _ -> State.dangling_table!(state)
      end

    # Eagerly flush any deferred-append `order_tail` and build the O(1)
    # iteration memo so subsequent instruction_count are index lookups rather than
    # linear scans. The first call to `lua_next` for a given iteration
    # pays the cost once; the rest see a clean `order` and a live memo.
    {table, state} =
      if table.order_tail == [] and table.order_index != nil do
        {table, state}
      else
        flushed = Table.flush_order(table)
        {flushed, State.put_table(state, id, flushed)}
      end

    case Table.next_entry(table, key) do
      :invalid_key ->
        raise ArgumentError,
          function_name: "next",
          arg_num: 2,
          details: "invalid key to 'next'",
          state: state

      nil ->
        {[nil, nil], state}

      {k, v} ->
        {[k, v], state}
    end
  end

  defp lua_next(args, _state), do: raise(table_argument_error("next", args))

  # pairs(table) — returns next, table, nil, or the first three results of the
  # table's __pairs metamethod called with it (Lua 5.3 §6.1).
  defp lua_pairs([{:tref, id} = tref | _], state) do
    case metafield(state, id, "__pairs") do
      nil ->
        {[State.get_global(state, "next"), tref, nil], state}

      metamethod ->
        {results, state} = Executor.call_function(metamethod, [tref], state)
        {first_three(results), state}
    end
  end

  defp lua_pairs([], _state), do: raise(ArgumentError.value_expected("pairs", 1))

  defp lua_pairs([v | _], _state), do: raise(ArgumentError.type_error("pairs", 1, "table", Value.type_name(v)))

  # Without copying the results, of which there may be many.
  defp first_three([a, b, c | _]), do: [a, b, c]
  defp first_three(results), do: Enum.take(results ++ [nil, nil, nil], 3)

  # ipairs(v) — returns iterator function, v, 0. As in PUC-Lua any value with an
  # index is taken. One which cannot have an index is named here, rather than by
  # the iterator's first read, which could not say what was wrong with the call.
  defp lua_ipairs([value | _], state) do
    case Value.type_name(value) do
      type when type in ["nil", "boolean", "number", "function"] ->
        raise ArgumentError.type_error("ipairs", 1, "table", type)

      _ ->
        ipairs_iterator(value, state)
    end
  end

  defp lua_ipairs([], _state), do: raise(ArgumentError.value_expected("ipairs", 1))

  defp ipairs_iterator(value, state) do
    # Per Lua 5.3 §6.1, ipairs reads through the indexing operator, so
    # __index is honoured. Iteration stops at the first nil.
    iterator =
      {:native_func,
       fn [table_ref, index], state ->
         i = index + 1

         case Executor.table_index(table_ref, i, state) do
           {nil, state} -> {[nil], state}
           {v, state} -> {[i, v], state}
         end
       end}

    {[iterator, value, 0], state}
  end

  # select(index, ...) — returns arguments starting from index
  # select('#', ...) — returns count of arguments
  defp lua_select(["#" | args], state) do
    count = length(args)
    {[count], Limits.charge!(state, count)}
  end

  defp lua_select([index | args], state) when is_integer(index) and index > 0 do
    state = Limits.charge_elements!(state, args)
    {Enum.drop(args, index - 1), state}
  end

  defp lua_select([index | args], state) when is_integer(index) and index < 0 and -index <= length(args) do
    state = Limits.charge_elements!(state, args)
    {Enum.take(args, index), state}
  end

  defp lua_select([index | _], _state) when is_integer(index),
    do: raise(ArgumentError, function_name: "select", arg_num: 1, details: "index out of range")

  # A string index starting with `#` counts; any other index is an integer
  # argument.
  defp lua_select(["#" <> _ | args], state), do: lua_select(["#" | args], state)

  defp lua_select(args, state), do: lua_select([Args.integer(args, 1, "select") | Enum.drop(args, 1)], state)

  # load(chunk, chunkname, mode, env) — loads a Lua chunk
  # `chunk` may be either a string or a reader function. A reader function
  # is called repeatedly; each call must return a string piece, and the
  # chunk ends when it returns nil, an empty string, or no value.
  # Returns the compiled function, or (nil, error message) on failure.
  # The chunk name and mode are checked as `luaL_optstring` checks them.
  defp lua_load(args, state) do
    chunkname = Args.opt_string(args, 2, "load", nil)
    mode = Args.opt_string(args, 3, "load", nil)

    mode = mode || "bt"
    # The mode is a string of the script's, and may be a long one.
    state = Limits.charge!(state, byte_size(mode))
    options = %{chunkname: chunkname, mode: mode, text?: String.contains?(mode, "t"), env: load_env_arg(args, state)}

    load_chunk(args, options, state)
  end

  defp load_chunk([chunk | _], options, state) when is_binary(chunk) do
    compile_loaded_chunk(chunk, options.chunkname || chunk, options, state)
  end

  defp load_chunk([{tag, _, _} = reader | _], options, state) when tag in [:lua_closure, :compiled_closure] do
    load_from_reader(reader, options, state)
  end

  defp load_chunk([{:native_func, _} = reader | _], options, state) do
    load_from_reader(reader, options, state)
  end

  # A number is a string chunk, as for any string argument.
  defp load_chunk([chunk | rest], options, state) when is_lua_number(chunk) do
    load_chunk([Value.to_string(chunk) | rest], options, state)
  end

  defp load_chunk([other | _], _options, _state), do: Args.type_error!(other, 1, "load", "function")
  defp load_chunk([], _options, _state), do: Args.type_error!(:no_value, 1, "load", "function")

  # Calls the reader function in a loop, accumulating string pieces until
  # it signals end-of-chunk (nil or ""). Bails out with `(nil, error_msg)`
  # if the reader ever returns a non-string non-nil value, mirroring the
  # behavior of Lua 5.3's reference implementation.
  defp load_from_reader(reader, options, state) do
    # Only strings come out of the reader, so what one call leaves behind the
    # next may free.
    result =
      State.above_floor(state, fn state ->
        collect_reader_chunks(reader, state.next_id, state, options.text?, [], 0)
      end)

    case result do
      {{:ok, source}, state} -> compile_loaded_chunk(source, options.chunkname || "=(load)", options, state)
      {{:error, msg}, state} -> {[nil, msg], state}
    end
  end

  # The optional 4th argument to `load(chunk, chunkname, mode, env)` is the
  # environment the loaded chunk sees as `_ENV`, nil included. When it is not
  # given, that is the global table `_G` (Lua 5.3 §6.1).
  defp load_env_arg([_chunk, _chunkname, _mode, env | _], _state), do: env
  defp load_env_arg(_args, state), do: State.g_ref(state)

  # An error the reader raises is load's own failure: (nil, the error value).
  defp call_reader(reader, floor, state) do
    {:ok, Executor.call_callback(reader, [], state, floor)}
  rescue
    exception ->
      state = ProtectedCall.unwind(state, exception)
      {:error, ProtectedCall.resolvable(ProtectedCall.caught_value(exception), state), state}
  end

  defp collect_reader_chunks(reader, floor, state, text?, acc, size) do
    case call_reader(reader, floor, state) do
      {:ok, {results, state}} -> take_reader_chunk(results, reader, floor, state, text?, acc, size)
      {:error, value, state} -> {{:error, value}, state}
    end
  end

  # When the mode refuses a text chunk the first piece settles it, and the reader
  # is not called again.
  defp take_reader_chunk(results, reader, floor, state, text?, acc, size) do
    case results do
      [] ->
        {{:ok, IO.iodata_to_binary(Enum.reverse(acc))}, state}

      [nil | _] ->
        {{:ok, IO.iodata_to_binary(Enum.reverse(acc))}, state}

      ["" | _] ->
        {{:ok, IO.iodata_to_binary(Enum.reverse(acc))}, state}

      [piece | _] when is_binary(piece) ->
        # A reader that never signals end-of-input would otherwise accumulate
        # chunks until the host runs out of memory. Bound the total source
        # size with the same ceiling used for string allocations. Note this
        # raises rather than returning load's documented `(nil, message)`
        # pair: an oversized reader is a DoS attempt, not a recoverable
        # syntax error, so we surface it as a catchable runtime error
        # (caught by `pcall`) instead of a quiet load failure.
        size = size + byte_size(piece)

        # The source limit refuses as soon as the pieces pass it, with load's
        # own `(nil, message)`, and before anything is joined.
        case Limits.check_source_size(size, state.cold.max_source_bytes) do
          :ok ->
            Limits.check_string_size!(size, state.max_string_bytes, state)

            if text?,
              do: collect_reader_chunks(reader, floor, state, text?, [piece | acc], size),
              else: {{:ok, piece}, state}

          {:error, msg} ->
            {{:error, msg}, state}
        end

      [bad | _] ->
        {{:error, "reader function must return a string (got #{Value.type_name(bad)})"}, state}
    end
  end

  # This library has no binary chunks, so a mode without "t" loads nothing.
  defp compile_loaded_chunk(_source, _chunkname, %{text?: false, mode: mode}, state) do
    # The message copies the mode.
    state = Limits.charge!(state, byte_size(mode))
    {[nil, "attempt to load a text chunk (mode is '#{mode}')"], state}
  end

  defp compile_loaded_chunk(source, chunkname, %{env: env}, state) do
    case Limits.check_source_size(byte_size(source), state.cold.max_source_bytes) do
      :ok -> compile_chunk(source, chunk_id(chunkname), env, Limits.charge_compile!(state, source))
      {:error, msg} -> {[nil, msg], state}
    end
  end

  # How messages name a chunk, as PUC-Lua's `luaO_chunkid` writes it: "=name"
  # is name, "@file" is file, and any other name is the start of a string's
  # first line, inside [string "..."].
  defp chunk_id("=" <> name), do: chunk_id_part(name, 59)

  defp chunk_id("@" <> name) when byte_size(name) <= 59, do: chunk_id_part(name, 59)

  defp chunk_id("@" <> name), do: "..." <> chunk_id_part(binary_part(name, byte_size(name) - 56, 56), 56)

  defp chunk_id(source) do
    [line | rest] = :binary.split(binary_part(source, 0, min(byte_size(source), 46)), "\n")

    if rest == [] and byte_size(source) < 45 do
      ~s([string "#{chunk_id_part(line, 45)}"])
    else
      ~s([string "#{chunk_id_part(line, 45)}..."])
    end
  end

  # A copy, so that the name does not keep a whole source alive. Messages are
  # UTF-8, so a byte that is not part of a character is replaced.
  defp chunk_id_part(name, max) do
    name |> binary_part(0, min(byte_size(name), max)) |> String.replace_invalid() |> :binary.copy()
  end

  defp compile_chunk(source, chunk_id, env, state) do
    with {:ok, ast} <- Lua.Parser.parse_structured(source, max_nesting_depth: state.cold.max_nesting_depth),
         {:ok, prototype} <- Lua.Compiler.compile(ast, source: chunk_id) do
      # A loaded chunk's sole upvalue is `_ENV`. Back it with a real cell
      # holding `env` so `load_env` sources it (instead of `_G`), the chunk's
      # global writes route through `env`, and `debug.getupvalue`/`setupvalue`
      # can read and mutate it.
      {env_cell, state} = State.alloc_cell(state, env)

      # When the bytecode compiler accepts the loaded chunk, surface
      # it as a `:compiled_closure` so the dispatcher takes over.
      # Otherwise fall back to the standard interpreted closure.
      closure =
        case prototype.bytecode do
          nil -> {:lua_closure, prototype, {env_cell}}
          _ -> {:compiled_closure, prototype, {env_cell}}
        end

      {[closure], state}
    else
      {:error, reason} -> {[nil, load_error_message(reason, chunk_id)], state}
    end
  end

  # One line, "chunk:line: message", as PUC-Lua's load returns it.
  defp load_error_message([%{position: %{line: line}, message: message}], chunk_id),
    do: "#{chunk_id}:#{line}: #{plain_syntax(one_line(message))}"

  defp load_error_message([%{message: message}], chunk_id), do: "#{chunk_id}: #{one_line(message)}"
  defp load_error_message(message, chunk_id) when is_binary(message), do: "#{chunk_id}: #{one_line(message)}"

  defp one_line(message), do: message |> String.split("\n", trim: true) |> Enum.map_join(" ", &String.trim/1)

  # The parser names the tokens it wanted as it holds them
  # ("Expected :keyword::end, got :eof"). A script reads them as they are
  # written, as PUC-Lua words it.
  defp plain_syntax("Expected :" <> _ = message) do
    case Regex.run(~r/\AExpected (:\w+(?:::\w+)?)(?:, got (.+))?\z/, message) do
      [_, wanted] -> "#{token_text(wanted)} expected"
      [_, wanted, got] -> "#{token_text(wanted)} expected near #{token_text(got)}"
      nil -> message
    end
  end

  defp plain_syntax(message), do: message

  @token_text %{
    "lparen" => "(",
    "rparen" => ")",
    "lbrace" => "{",
    "rbrace" => "}",
    "lbracket" => "[",
    "rbracket" => "]",
    "semicolon" => ";",
    "comma" => ",",
    "dot" => ".",
    "colon" => ":",
    "double_colon" => "::",
    "assign" => "="
  }

  defp token_text(":eof"), do: "<eof>"
  defp token_text(":identifier"), do: "<name>"
  defp token_text(":number"), do: "<number>"
  defp token_text(":keyword::" <> word), do: "'#{word}'"
  defp token_text(":identifier:" <> literal), do: "'#{String.trim(literal, "\"")}'"
  defp token_text(":number:" <> literal), do: "'#{literal}'"
  defp token_text(":string" <> _), do: "<string>"

  defp token_text(token) do
    case Regex.run(~r/\A:(?:delimiter|operator)::(\w+)\z/, token) do
      [_, name] -> "'#{Map.get(@token_text, name, name)}'"
      nil -> token
    end
  end

  # setmetatable(table, metatable) — sets the metatable for a table
  defp lua_setmetatable([{:tref, _} = tref, metatable | _], state) do
    # Check for __metatable protection on existing metatable
    table = State.get_table(state, tref)

    case table.metatable do
      {:tref, mt_id} ->
        mt = State.fetch_table!(state, mt_id)

        if Map.has_key?(mt.data, "__metatable") do
          raise RuntimeError, value: "cannot change a protected metatable"
        end

      _ ->
        :ok
    end

    # Validate metatable is nil or a table
    case metatable do
      nil ->
        state = State.update_table(state, tref, fn table -> %{table | metatable: nil} end)
        {[tref], state}

      {:tref, _} = mt_ref ->
        state = State.update_table(state, tref, fn table -> %{table | metatable: mt_ref} end)
        {[tref], state}

      _ ->
        raise ArgumentError,
          function_name: "setmetatable",
          arg_num: 2,
          expected: "nil or table"
    end
  end

  defp lua_setmetatable([{:tref, _}], _state) do
    raise ArgumentError, function_name: "setmetatable", arg_num: 2, expected: "nil or table"
  end

  defp lua_setmetatable([non_table | _], _state) do
    raise ArgumentError,
      function_name: "setmetatable",
      arg_num: 1,
      expected: "table",
      got: Value.type_name(non_table)
  end

  defp lua_setmetatable([], _state), do: Args.type_error!(:no_value, 1, "setmetatable", "table")

  # getmetatable(object) — returns the metatable of an object
  defp lua_getmetatable([{:tref, _} = tref | _], state) do
    table = State.get_table(state, tref)

    case table.metatable do
      nil ->
        {[nil], state}

      {:tref, mt_id} = mt_ref ->
        mt = State.fetch_table!(state, mt_id)

        # If metatable has __metatable field, return that instead
        case Map.get(mt.data, "__metatable") do
          nil -> {[mt_ref], state}
          sentinel -> {[sentinel], state}
        end
    end
  end

  defp lua_getmetatable([value | _], state) when is_binary(value) do
    # For strings, return the string metatable if set
    case Map.get(state.metatables, "string") do
      nil -> {[nil], state}
      mt_ref -> {[mt_ref], state}
    end
  end

  defp lua_getmetatable([{:udref, id} | _], state) do
    case state.userdata do
      %{^id => %FileHandle{}} -> {[Map.get(state.metatables, "FILE*")], state}
      _ -> {[nil], state}
    end
  end

  defp lua_getmetatable([_other | _], state) do
    {[nil], state}
  end

  defp lua_getmetatable([], _state) do
    raise ArgumentError.value_expected("getmetatable", 1)
  end

  # Install the package table and what `require` works with: `loaded`,
  # `preload`, `searchers` and the two strings.
  defp install_package_table(state) do
    # Create package.loaded table (initially empty)
    {loaded_tref, state} = State.alloc_table(state)

    # Create package.preload table (initially empty)
    {preload_tref, state} = State.alloc_table(state)

    # The searchers `require` asks, in order. There is no C loader here, so no
    # searchers for C libraries.
    {searchers_tref, state} = State.alloc_table(state)

    state =
      State.update_table(state, searchers_tref, fn searchers ->
        searchers
        |> Table.put(1, {:native_func, &preload_searcher/2})
        |> Table.put(2, {:native_func, &file_searcher/2})
      end)

    package_data = %{
      "loaded" => loaded_tref,
      "preload" => preload_tref,
      "searchers" => searchers_tref,
      # A copy of `state.cold.module_paths` for scripts to read; `require` does not
      # search by it.
      "path" => state.cold.module_paths,
      # Directory separator, path separator, substitution mark, executable
      # directory mark and ignore mark, one to a line (Lua 5.3 §6.3).
      "config" => "/\n;\n?\n!\n-\n"
    }

    {package_tref, state} = State.alloc_table(state, package_data)

    state = State.set_global(state, "package", package_tref)

    # Cache "package" itself in package.loaded, and hand the caller the
    # `loaded` tref so the library installs that follow do not each re-resolve
    # it through the `package` global.
    state = cache_in_loaded(state, loaded_tref, "package", package_tref)
    {cache_in_loaded(state, loaded_tref, "_G", State.g_ref(state)), loaded_tref}
  end

  # require(modname) — loads a Lua module
  defp lua_require([modname | _], state) when is_binary(modname) do
    package = fetch_package!(state)

    case Map.get(package.data, "loaded") do
      {:tref, loaded_id} ->
        case Table.get(State.fetch_table!(state, loaded_id), modname) do
          # As in PUC-Lua, `false` counts as not loaded.
          missing when missing in [nil, false] and is_map_key(state.cold.loading, modname) ->
            # A module that requires itself, directly or through others, gets
            # `true` instead of running again without end (e.g. a test file named
            # `utf8.lua` calling `require'utf8'`).
            {[true], state}

          missing when missing in [nil, false] ->
            load_unloaded(modname, package, state)

          result ->
            # Already loaded, return cached result
            {[result], state}
        end

      _ ->
        raise RuntimeError, value: "'package.loaded' must be a table", state: state
    end
  end

  defp lua_require(args, state), do: lua_require([Args.string(args, 1, "require")], state)

  # Loads a module with its name in `state.cold.loading`. A load that raises needs no
  # cleanup: a protected call restores that field with the rest of the control
  # state, and nothing has gone into `package.loaded`, so `require` tries again.
  defp load_unloaded(modname, package, state) do
    state = %{state | cold: %{state.cold | loading: Map.put(state.cold.loading, modname, true)}}

    {loader, extra, state} = find_loader(modname, package, state)
    {results, state} = Executor.call_function(loader, [modname, extra], state)
    {result, state} = store_loaded(state, modname, List.first(results))

    {[result], %{state | cold: %{state.cold | loading: Map.delete(state.cold.loading, modname)}}}
  end

  defp fetch_package!(state) do
    case State.get_global(state, "package") do
      {:tref, package_id} -> State.fetch_table!(state, package_id)
      _ -> raise RuntimeError, value: "'package' must be a table", state: state
    end
  end

  # Asks each of `package.searchers` in turn for a loader, as PUC-Lua does: a
  # function is the loader, and the value after it is the loader's second
  # argument; a string says why that searcher found nothing.
  defp find_loader(modname, package, state) do
    case Map.get(package.data, "searchers") do
      {:tref, searchers_id} -> find_loader(modname, searchers_id, 1, [], 0, state)
      _ -> raise RuntimeError, value: "'package.searchers' must be a table", state: state
    end
  end

  # The table is read again at each step, so a searcher may add to it.
  defp find_loader(modname, searchers_id, index, reasons, bytes, state) do
    case Table.get(State.fetch_table!(state, searchers_id), index) do
      nil ->
        raise RuntimeError,
          value: IO.iodata_to_binary(["module '#{modname}' not found:" | Enum.reverse(reasons)]),
          state: state

      searcher ->
        {results, state} = Executor.call_function(searcher, [modname], state)
        found = List.first(results)

        cond do
          Value.type_name(found) == "function" ->
            {found, Enum.at(results, 1), state}

          is_binary(found) or is_number(found) ->
            reason = if is_binary(found), do: found, else: Value.to_string(found)
            bytes = bytes + byte_size(reason)
            Limits.check_string_size!(bytes, state.max_string_bytes, state)
            find_loader(modname, searchers_id, index + 1, [reason | reasons], bytes, state)

          true ->
            find_loader(modname, searchers_id, index + 1, reasons, bytes, state)
        end
    end
  end

  # The first of `package.searchers`: a loader registered in `package.preload`.
  defp preload_searcher([modname | _], state) when is_binary(modname) do
    with {:tref, preload_id} <- Map.get(fetch_package!(state).data, "preload"),
         loader when not is_nil(loader) <- Table.get(State.fetch_table!(state, preload_id), modname) do
      {[loader], state}
    else
      _ -> {[searcher_reason(["\n\tno field package.preload['", modname, "']"], state)], state}
    end
  end

  defp preload_searcher(args, _state), do: raise_searcher_argument(args)

  # The second of `package.searchers`: a Lua file. It looks only in the paths the
  # host configured. They are read from the state, which a script cannot write,
  # never from `package.path`, so calling it finds no more than `require` does.
  # A host that blocked `require` with `Lua.sandbox/2` but left `package` must not
  # have left a second way to read files.
  defp file_searcher([modname | _], state) when is_binary(modname) do
    if require_sandboxed?(state), do: {["\n\trequire is sandboxed"], state}, else: search_files(modname, state)
  end

  defp file_searcher(args, _state), do: raise_searcher_argument(args)

  # What the host blocked, read from the state, not from the `require` global,
  # which a script may wrap or replace.
  defp require_sandboxed?(%{cold: %{sandbox: {_started_as, paths}}}) do
    Enum.any?(paths, fn path -> Enum.map(path, &to_string/1) in [["require"], ["_G", "require"]] end)
  end

  defp search_files(modname, state) do
    patterns = String.split(state.cold.module_paths, ";", trim: true)

    case find_module_file(modname, patterns, state.cold.max_source_bytes) do
      {:ok, file_path, content} ->
        {loader, state} = file_loader(modname, file_path, content, state)
        {[loader, file_path], state}

      {:too_large, file_path, message} ->
        raise_load_error(modname, file_path, message, state)

      {:error, tried} ->
        {[searcher_reason(Enum.map(tried, &["\n\tno file '", &1, "'"]), state)], state}
    end
  end

  # A script can call a searcher itself, so each holds its own string to the
  # limit, before building it.
  defp searcher_reason(reason, state) do
    Limits.check_string_size!(IO.iodata_length(reason), state.max_string_bytes, state)
    IO.iodata_to_binary(reason)
  end

  defp raise_searcher_argument([]), do: raise(ArgumentError.value_expected("searcher", 1))

  defp raise_searcher_argument([other | _]) do
    raise ArgumentError, function_name: "searcher", arg_num: 1, expected: "string", got: Value.type_name(other)
  end

  # Compiles a module file into the function that runs it, which receives the
  # loader's arguments as `...`. A file that does not compile fails the search.
  defp file_loader(modname, file_path, content, state) do
    compile_module(modname, file_path, content, Limits.charge_compile!(state, content))
  end

  # Takes the state already charged, so a module that does not compile keeps the
  # charge on the error it raises.
  defp compile_module(modname, file_path, content, state) do
    with {:ok, ast} <- Lua.Parser.parse(content, max_nesting_depth: state.cold.max_nesting_depth),
         {:ok, proto} <- Lua.Compiler.compile(ast) do
      {{:native_func, &run_module(&1, &2, proto)}, state}
    else
      {:error, msg} -> raise_load_error(modname, file_path, msg, state)
    end
  end

  defp run_module(args, state, proto) do
    # `require` runs mid-evaluation: inherit the caller's instruction budget
    # instead of resetting it, so a looping module body counts against the same
    # `:max_instructions` and the pre-require work is preserved.
    {:ok, results, state} = Lua.VM.execute(%{proto | varargs: args}, state, reset_instructions: false)
    {results, state}
  end

  defp raise_load_error(modname, file_path, msg, state) do
    raise RuntimeError,
      value: "error loading module '#{modname}' from file '#{file_path}':\n#{msg}",
      state: state
  end

  # Records what a loader returned, as PUC-Lua does: a value other than nil goes
  # into `package.loaded`; after that, if there is still nothing there, `true`
  # does. `require` returns what is there.
  defp store_loaded(state, modname, value) do
    case get_package_loaded_ref(state) do
      {:tref, _} = loaded ->
        state = if is_nil(value), do: state, else: cache_in_loaded(state, loaded, modname, value)

        case Table.get(State.fetch_table!(state, elem(loaded, 1)), modname) do
          nil -> {true, cache_in_loaded(state, loaded, modname, true)}
          stored -> {stored, state}
        end

      _ ->
        {if(is_nil(value), do: true, else: value), state}
    end
  end

  # Cache the module result in an already-resolved package.loaded table
  defp cache_in_loaded(state, loaded_ref, modname, result) do
    State.update_table(state, loaded_ref, fn loaded_table ->
      Table.put(loaded_table, modname, result)
    end)
  end

  # The package.loaded table reference, or `nil` if a script has removed it
  defp get_package_loaded_ref(state) do
    with {:tref, package_id} <- State.get_global(state, "package"),
         {:tref, _} = loaded_ref <- Map.get(State.fetch_table!(state, package_id).data, "loaded") do
      loaded_ref
    else
      _ -> nil
    end
  end

  # Find a module file by searching the patterns. When there is none, returns
  # the file names that were tried. A file over `max_source_bytes` ends the
  # search: a later match is not loaded in its place.
  defp find_module_file(modname, patterns, max_bytes) do
    case module_file_name(modname) do
      {:ok, resolved} ->
        paths = Enum.map(patterns, &String.replace(&1, "?", resolved))

        Enum.find_value(paths, {:error, paths}, fn file_path ->
          case Limits.read_source(file_path, max_bytes) do
            {:ok, content} -> {:ok, file_path, content}
            {:too_large, message} -> {:too_large, file_path, message}
            {:error, _} -> nil
          end
        end)

      :error ->
        {:error, []}
    end
  end

  # Turns a module name from a script into the text that replaces `?` in a
  # pattern. The dots become separators, and each part between them must be a
  # plain file name: not empty, so the result cannot begin with a separator, and
  # with no separator or NUL byte of its own. No part can hold a dot, so none
  # can be `..` and the result cannot climb out of the pattern's directory.
  # Symlinks are followed: what is inside that directory is the host's choice.
  defp module_file_name(modname) do
    parts = String.split(modname, ".")

    if Enum.all?(parts, &(&1 != "" and not String.contains?(&1, ["/", "\\", <<0>>]))) do
      {:ok, Enum.join(parts, "/")}
    else
      :error
    end
  end

  # A value as `tostring` writes it (Lua 5.3 `luaL_tolstring`): what
  # `__tostring` returns, else for a table with a string `__name` that name in
  # place of its type.
  defp value_to_string_with_mt(value, state) do
    case value do
      {:udref, id} = udref ->
        case state.userdata do
          %{^id => %FileHandle{}} -> {Lua.VM.Stdlib.Io.describe(udref, state), state}
          _ -> {Value.to_string(value), state}
        end

      {:tref, id} ->
        case metafield(state, id, "__tostring") do
          nil -> named_string(value, metafield(state, id, "__name"), state)
          metamethod -> call_tostring(metamethod, value, state)
        end

      _ ->
        {Value.to_string(value), state}
    end
  end

  defp call_tostring(metamethod, value, state) do
    case Executor.call_function(metamethod, [value], state) do
      {[result | _], state} when is_binary(result) -> {result, state}
      {[result | _], state} when is_lua_number(result) -> {Value.to_string(result), state}
      {_, state} -> raise_script_error("'__tostring' must return a string", state)
    end
  end

  # The name is a string of the script's and the result copies it, so it is held
  # to the string limit and charged, before it is built.
  defp named_string(value, name, state) when is_binary(name) do
    [_type, address] = :binary.split(Value.to_string(value), ": ")
    size = byte_size(name) + 2 + byte_size(address)
    Limits.check_string_size!(size, state.max_string_bytes, state)
    state = Limits.charge!(state, size)
    {"#{name}: #{address}", state}
  end

  defp named_string(value, _name, state), do: {Value.to_string(value), state}

  defp metafield(state, id, name) do
    case State.fetch_table!(state, id).metatable do
      {:tref, mt_id} -> Map.get(State.fetch_table!(state, mt_id).data, name)
      _ -> nil
    end
  end

  # An error a library function raises in the script's own line, as PUC-Lua's
  # `luaL_error` does.
  defp raise_script_error(message, state) do
    {line, source} = Executor.current_position()
    {prefix_line, prefix_source} = script_position(state)

    raise RuntimeError,
      value: message,
      lua_value: position_prefixed(message, 1, prefix_line, prefix_source),
      line: line,
      source: source,
      state: state
  end

  # Takes the options of Lua 5.3 and 5.4. With `gc: :auto` they answer for the
  # collector that is running; without it nothing is collected, and they answer
  # as they always have. A script cannot stop the collector or change its pacing,
  # which protect the host's memory.
  defp lua_collectgarbage(args, %State{gc: %{auto?: auto?}} = state) do
    case Args.opt_string(args, 1, "collectgarbage", "collect") do
      "count" when auto? ->
        {[GC.estimate_kilobytes(state)], state}

      "count" ->
        {[0.0, 0], state}

      "collect" when auto? ->
        {[0], GC.request(state, :major)}

      "step" when auto? ->
        {[true], GC.request(state, :step)}

      "isrunning" ->
        {[true], state}

      "setpause" when auto? ->
        {[state.gc.major_pause], state}

      mode when mode in ~w(collect stop restart step setpause setstepmul generational incremental) ->
        {[0], state}

      mode ->
        raise ArgumentError, function_name: "collectgarbage", arg_num: 1, details: "invalid option '#{mode}'"
    end
  end

  # dofile stub — not supported in embedded mode
  defp lua_dofile(_args, _state) do
    raise RuntimeError, value: "dofile not supported in embedded mode"
  end

  # Install global 'unpack' as alias for table.unpack
  defp install_unpack_alias(state) do
    case State.get_global(state, "table") do
      {:tref, id} ->
        table = State.fetch_table!(state, id)

        case Map.get(table.data, "unpack") do
          nil -> state
          unpack_fn -> State.set_global(state, "unpack", unpack_fn)
        end

      _ ->
        state
    end
  end
end
