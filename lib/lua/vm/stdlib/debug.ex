defmodule Lua.VM.Stdlib.Debug do
  @moduledoc """
  Lua 5.3 debug standard library.

  Provides introspection and debugging facilities. Many functions are stubs
  that return plausible values since full debug support is not needed for
  most embedded use cases.

  `Lua.new/1` sandboxes every one of these but `getinfo` and `traceback` by
  default.

  ## Functions

  - `debug.getinfo(f [, what])` - Returns info about a function
  - `debug.traceback([message [, level]])` - Returns a traceback string
  - `debug.getmetatable(obj)` - Returns metatable bypassing __metatable
  - `debug.setmetatable(obj, mt)` - Sets metatable bypassing __metatable
  - `debug.getlocal(level, local)` - Stub returning nil
  - `debug.setlocal(level, local, value)` - Stub returning nil
  - `debug.sethook([hook, mask [, count]])` - Stub no-op
  - `debug.gethook([thread])` - Stub returning nil
  - `debug.getupvalue(f, up)` - Returns the name and value of an upvalue
  - `debug.setupvalue(f, up, value)` - Sets an upvalue, returning its name
  - `debug.upvalueid(f, n)` - Stub returning nil
  """

  @behaviour Lua.VM.Stdlib.Library

  import Lua.VM.Special, only: [is_special: 1]

  alias Lua.VM.ArgumentError
  alias Lua.VM.Executor
  alias Lua.VM.Limits
  alias Lua.VM.State
  alias Lua.VM.Stdlib.Args
  alias Lua.VM.Value

  @impl true
  def lib_name, do: "debug"

  @doc false
  def docs do
    [
      {"debug.getinfo", "f [, what]", "Returns a table about a function or a level of the call stack.",
       partial:
         "There is no istailcall or activelines, and no func: the function a level runs may be one the script" <>
           " was never given. A level has only source, short_src, currentline, what, name and namewhat, and its" <>
           " what is \"Lua\". The what argument is ignored."},
      {"debug.getlocal", "f, local", "Reads a local variable of a stack level.",
       partial:
         "It returns nil. Left out on purpose: the library runs scripts inside a program, and is not there to" <>
           " debug them."},
      {"debug.getmetatable", "value", "Returns the metatable of a value, ignoring __metatable.",
       partial:
         "Only for tables and strings. For another value, such as a file, it returns nil, so that a script" <>
           " cannot reach into what the host keeps."},
      {"debug.getupvalue", "f, up", "Returns the name and value of an upvalue of a function.",
       partial: "It reads the upvalues of Lua functions only."},
      {"debug.gethook", "", "Returns the current hook.",
       partial: "No hook can be set, so it always returns nil, an empty string and 0."},
      {"debug.sethook", "hook, mask [, count]", "Sets a hook function.",
       partial:
         "The hook is never called. Left out on purpose: looking for one would slow every script." <>
           " The :max_instructions option of Lua.new/1 bounds how long a script runs."},
      {"debug.setlocal", "level, local, value", "Sets a local variable of a stack level.",
       partial: "It changes nothing. Left out on purpose, as debug.getlocal is."},
      {"debug.setmetatable", "value, table", "Sets the metatable of a value.",
       partial:
         "It only changes tables. For another type it does nothing, so that one script cannot change how all" <>
           " numbers or functions behave."},
      {"debug.setupvalue", "f, up, value", "Sets the value of an upvalue of a function.",
       partial: "It changes the upvalues of Lua functions only."},
      {"debug.traceback", "[message [, level]]", "Returns a string with a traceback of the call stack.",
       differs:
         "The lines name no function: one run by pcall or as a callback keeps no name. There is no \"[C]\"" <>
           " line for a library function. The message handler of xpcall runs after the failing calls have" <>
           " returned, so a traceback taken in it does not show them.", limits: "max_string_bytes"},
      {"debug.upvalueid", "f, n", "Returns an identifier for an upvalue of a function.",
       partial: "It returns nil for every upvalue: there is no light userdata here to identify one with."},
      {"debug.debug", "", "Starts an interactive prompt.", missing: true},
      {"debug.getregistry", "", "Returns the registry table.", missing: true},
      {"debug.getuservalue", "u", "Returns the value associated with a userdata.", missing: true},
      {"debug.setuservalue", "udata, value", "Associates a value with a userdata.", missing: true},
      {"debug.upvaluejoin", "f1, n1, f2, n2", "Makes two closures share an upvalue.", missing: true}
    ]
  end

  @impl true
  def install(state) do
    {tref, state} = State.alloc_table(state, functions())
    State.set_global(state, "debug", tref)
  end

  # Every name `install/1` puts in `debug`. `Lua.new/1` builds its default
  # sandbox from this.
  @doc false
  @spec function_names() :: [String.t()]
  def function_names, do: Map.keys(functions())

  defp functions do
    %{
      "getinfo" => {:native_func, &debug_getinfo/2},
      "traceback" => {:native_func, &debug_traceback/2},
      "getmetatable" => {:native_func, &debug_getmetatable/2},
      "setmetatable" => {:native_func, &debug_setmetatable/2},
      "getlocal" => {:native_func, &debug_getlocal/2},
      "setlocal" => {:native_func, &debug_setlocal/2},
      "sethook" => {:native_func, &debug_sethook/2},
      "gethook" => {:native_func, &debug_gethook/2},
      "getupvalue" => {:native_func, &debug_getupvalue/2},
      "setupvalue" => {:native_func, &debug_setupvalue/2},
      "upvalueid" => {:native_func, &debug_upvalueid/2}
    }
  end

  # debug.getinfo(f [, what]) — returns table with function info, or nil for a
  # level outside the stack. A level is an integer, or a float equal to one.
  defp debug_getinfo([level | rest], state) when is_float(level) or is_special(level) do
    # The first float past the integer range is 2^63.
    if is_float(level) and level >= -9_223_372_036_854_775_808.0 and level < 9_223_372_036_854_775_808.0 and
         trunc(level) == level do
      debug_getinfo([trunc(level) | rest], state)
    else
      raise ArgumentError,
        function_name: "debug.getinfo",
        arg_num: 1,
        details: "number has no integer representation"
    end
  end

  # Anything that is not a function is a level.
  defp debug_getinfo([level | rest], state)
       when is_binary(level) or is_boolean(level) or is_nil(level) or (is_tuple(level) and elem(level, 0) == :tref) do
    debug_getinfo([Args.integer!(level, 1, "debug.getinfo") | rest], state)
  end

  # The levels are the running function, its callers, the main chunk and then
  # the host that started it. Level 0 is `getinfo` itself. A function run by
  # `pcall` or as a callback has no frame of its own to count.
  defp debug_getinfo([level | _], state) when is_integer(level) and level < 0, do: {[nil], state}

  # Levels 1 and 2 exist on any stack. Above that, walk only as far as the
  # level asks: measuring the whole stack costs its depth on every call.
  defp debug_getinfo([level | rest], state) when is_integer(level) and level > 2 do
    state = charge_walk!(state, level - 2)

    case Enum.drop(state.call_stack, level - 3) do
      [] -> {[nil], state}
      _frames -> frame_info([level | rest], state)
    end
  end

  defp debug_getinfo([0 | rest], state), do: debug_getinfo([{:native_func, &debug_getinfo/2} | rest], state)

  defp debug_getinfo([_ | _] = args, state), do: frame_info(args, state)

  defp debug_getinfo([], state) do
    {info_tref, state} =
      State.alloc_table(state, %{
        "source" => "=?",
        "currentline" => -1,
        "what" => "main",
        "name" => nil
      })

    {[info_tref], state}
  end

  defp frame_info([func | rest], state) do
    _what = List.first(rest) || "flnStu"

    info =
      case func do
        {tag, proto, upvalues} when tag in [:lua_closure, :compiled_closure] ->
          # Only a chunk has an upvalue it did not capture, its `_ENV`. It has
          # no `function` keyword, so PUC-Lua defines it on line 0.
          main? = proto.upvalue_descriptors == [] and proto.upvalue_names == ["_ENV"]
          {first, last} = if main?, do: {0, 0}, else: proto.lines

          %{
            "source" => proto.source,
            "short_src" => short_source(proto.source),
            "currentline" => -1,
            "what" => if(main?, do: "main", else: "Lua"),
            "name" => nil,
            "linedefined" => first,
            "lastlinedefined" => last,
            "nups" => tuple_size(upvalues),
            "nparams" => proto.param_count,
            "isvararg" => proto.is_vararg
          }

        {tag, _} when tag in [:native_func, :lua_func] ->
          native_info()

        {:compiled_func, _, _} ->
          native_info()

        n when is_integer(n) ->
          stack_info_for_level(n, state)

        _ ->
          %{
            "source" => "=?",
            "currentline" => -1,
            "what" => "main",
            "name" => nil
          }
      end

    {info_tref, state} = State.alloc_table(state, info)
    {[info_tref], state}
  end

  # Per Lua 5.3, debug.getinfo(level) reports info about the function `level`
  # frames up the stack. Level 1 is the function that called `getinfo` (the
  # currently-running Lua chunk from the native callback's perspective).
  # Higher levels walk the saved call frames.
  defp stack_info_for_level(level, state) do
    {name, namewhat} = name_info_for_level(level, state)

    case stack_position_for_level(level, state) do
      {line, source} ->
        %{
          "short_src" => short_source(source || "=?"),
          "source" => source || "=?",
          "currentline" => line || -1,
          "what" => "Lua",
          "name" => name,
          "namewhat" => namewhat
        }

      nil ->
        %{
          "source" => "=?",
          "currentline" => -1,
          "what" => "main",
          "name" => name,
          "namewhat" => namewhat
        }
    end
  end

  # Neither this nor the answer for a Lua function has `func`: the function a
  # level runs can hold values the script was never given.
  defp native_info do
    %{
      "source" => "=[C]",
      "short_src" => "[C]",
      "currentline" => -1,
      "linedefined" => -1,
      "lastlinedefined" => -1,
      "what" => "C",
      "name" => nil,
      "nups" => 0,
      "nparams" => 0,
      "isvararg" => true
    }
  end

  # Reaching a frame walks those above it, so they are charged.
  defp charge_walk!(state, frames), do: Limits.charge!(state, min(max(frames, 0), state.call_depth))

  # A source as PUC-Lua's `short_src` writes it: without the `=` or `@` which
  # says what kind of name it is, and quoted when it is the chunk's own text.
  # A long name keeps its start after `=`, and its end after `@`, where a file's
  # own name is.
  @short_source_bytes 59

  defp short_source("=" <> name), do: binary_part(name, 0, min(byte_size(name), @short_source_bytes))
  defp short_source("@" <> name) when byte_size(name) <= @short_source_bytes, do: name
  defp short_source("@" <> name), do: "..." <> binary_part(name, byte_size(name), -(@short_source_bytes - 3))
  defp short_source(source), do: source

  # The `"n"` fields describe how the function at `level` was reached, recovered
  # from the caller's call instruction (Lua 5.3 §6.10, PUC-Lua `getfuncname`).
  # When a native callback is executing, the running Lua function's own frame is
  # the head of `call_stack`, so level `L` maps to `call_stack[L - 1]`. A frame
  # without a recovered name (e.g. a call through a temporary, or a function
  # reached by a tail call) reports `name == nil` / `namewhat == ""`.
  defp name_info_for_level(level, state) when level >= 1 do
    case Enum.at(state.call_stack, level - 1) do
      nil -> {nil, ""}
      frame -> {Executor.frame_name(frame), Executor.frame_namewhat(frame)}
    end
  end

  defp name_info_for_level(_level, _state), do: {nil, ""}

  defp stack_position_for_level(1, _state) do
    case Executor.current_position() do
      {nil, nil} -> nil
      pos -> pos
    end
  end

  defp stack_position_for_level(level, state) when level > 1 do
    case Enum.at(state.call_stack, level - 2) do
      nil -> nil
      frame -> {Executor.frame_line(frame), Executor.frame_source(frame)}
    end
  end

  defp stack_position_for_level(_, _state), do: nil

  # debug.traceback([message [, level]]) — returns traceback string
  defp debug_traceback([message | _], state)
       when not (is_nil(message) or is_binary(message) or is_number(message) or is_special(message)) do
    # A message that is not a string comes back untouched.
    {[message], state}
  end

  defp debug_traceback(args, state) do
    message = List.first(args)
    level = Args.opt_integer(args, 2, "debug.traceback", 1)

    header = "stack traceback:"

    prefix =
      if message do
        "#{Value.to_string(message)}\n#{header}"
      else
        header
      end

    # The frames skipped are paid for before the walk.
    state = charge_walk!(state, level - 2)

    # A deep stack makes a long traceback, so the size is tracked per frame
    # and the walk stops as soon as it passes the ceiling. What was built is
    # paid for before it is refused.
    {lines, size} =
      level
      |> traceback_positions(state)
      |> Enum.reduce_while({[prefix], byte_size(prefix)}, fn {line, source}, {acc, size} ->
        entry = "\n\t#{source || "?"}:#{line || 0}: in ?"
        size = size + byte_size(entry)
        step = if size > state.max_string_bytes, do: :halt, else: :cont
        {step, {[entry | acc], size}}
      end)

    state = Limits.charge!(state, size)
    Limits.check_string_size!(size, state.max_string_bytes, state)
    {[lines |> Enum.reverse() |> IO.iodata_to_binary()], state}
  end

  # Where each level from `level` up is: level 1 is the line running now, and
  # those above it are the calls which led there. The entries name no function,
  # because one run by `pcall` or as a callback has no frame to carry its name.
  defp traceback_positions(level, state) do
    position = &{Executor.frame_line(&1), Executor.frame_source(&1)}

    case level do
      level when level > 1 ->
        state.call_stack |> Enum.drop(level - 2) |> Stream.map(position)

      _ ->
        Stream.concat(List.wrap(stack_position_for_level(1, state)), Stream.map(state.call_stack, position))
    end
  end

  # debug.getmetatable(obj) — returns metatable bypassing __metatable protection
  defp debug_getmetatable([{:tref, _} = tref | _], state) do
    table = State.get_table(state, tref)

    case table.metatable do
      nil -> {[nil], state}
      mt_ref -> {[mt_ref], state}
    end
  end

  defp debug_getmetatable([value | _], state) when is_binary(value) do
    case Map.get(state.metatables, "string") do
      nil -> {[nil], state}
      mt_ref -> {[mt_ref], state}
    end
  end

  defp debug_getmetatable([_ | _], state), do: {[nil], state}
  defp debug_getmetatable([], state), do: {[nil], state}

  # debug.setmetatable(obj, mt) — sets metatable bypassing __metatable protection
  # The metatable is checked first and for any object, as PUC-Lua does. Only
  # tables take one here.
  defp debug_setmetatable([obj, mt | _], state) when is_nil(mt) or (is_tuple(mt) and elem(mt, 0) == :tref) do
    state =
      case obj do
        {:tref, _} -> State.update_table(state, obj, fn table -> %{table | metatable: mt} end)
        _ -> state
      end

    {[obj], state}
  end

  defp debug_setmetatable(args, _state) do
    raise ArgumentError,
      function_name: "debug.setmetatable",
      arg_num: 2,
      expected: "nil or table",
      got: got_type(args)
  end

  defp got_type([_, value | _]), do: Value.type_name(value)
  defp got_type(_), do: "no value"

  # debug.getupvalue(f, up) — returns the name and value of the up-th upvalue of
  # function `f`, or nil when `up` is out of range or `f` is not a Lua closure.
  defp debug_getupvalue([closure, n | _], state) do
    case upvalue_slot(closure, Args.integer!(n, 2, "debug.getupvalue")) do
      {:ok, name, cell} ->
        case state.upvalue_cells do
          %{^cell => value} -> {[name, value], state}
          _ -> State.dangling_cell!(state)
        end

      :error ->
        {[nil], state}
    end
  end

  defp debug_getupvalue(_args, state), do: {[nil], state}

  # debug.setupvalue(f, up, value) — assigns `value` to the up-th upvalue of
  # function `f`, returning its name (or nil when out of range / not a closure).
  defp debug_setupvalue([closure, n | rest], state) do
    value = List.first(rest)

    case upvalue_slot(closure, Args.integer!(n, 2, "debug.setupvalue")) do
      {:ok, name, cell} ->
        {[name], %{state | upvalue_cells: Map.put(state.upvalue_cells, cell, value)}}

      :error ->
        {[nil], state}
    end
  end

  defp debug_setupvalue(_args, state), do: {[nil], state}

  # Resolve the up-th (1-based) upvalue of a closure to {name, cell_ref}. Every
  # element of a closure's upvalue tuple is a cell ref keyed in
  # `state.upvalue_cells`; the name comes from the prototype's `upvalue_names`,
  # which is built alongside the upvalue tuple and is the same length by
  # construction.
  defp upvalue_slot({tag, proto, upvalues}, n) when tag in [:lua_closure, :compiled_closure] do
    index = n - 1

    if index >= 0 and index < tuple_size(upvalues) do
      {:ok, Enum.at(proto.upvalue_names, index), elem(upvalues, index)}
    else
      :error
    end
  end

  defp upvalue_slot(_closure, _n), do: :error

  # Stubs
  defp debug_getlocal(_args, state), do: {[nil], state}
  defp debug_setlocal(_args, state), do: {[nil], state}
  defp debug_sethook(_args, state), do: {[], state}
  defp debug_gethook(_args, state), do: {[nil, "", 0], state}
  defp debug_upvalueid(_args, state), do: {[nil], state}
end
