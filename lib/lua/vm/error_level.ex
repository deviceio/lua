defmodule Lua.VM.ErrorLevel do
  @moduledoc false

  # The `source:line:` prefix which `error` and `assert` give a string message
  # (Lua 5.3 §6.1).
  #
  # A function called by a library function, a metamethod or a `for` gets no
  # call frame, so the frames below it are not its callers as a script counts
  # them. Nothing is written to the state to say where such a call was made:
  # that call is the one place which knows, and it says so when an error passes
  # back through it.
  #
  # Level 1 is the line which is running, so its prefix is right wherever the
  # error goes, with one exception: `error` or `assert` called by a library
  # function (`pcall(error, "m")`) has no line. `:error_level` is then `:first`,
  # which costs a raise nothing more, and `direct/2` takes the prefix off.
  #
  # A higher level depends on the calls below. `error` words the message as if
  # none of them were such a call, keeps what it needs to word it again in
  # `:error_level`, and the first such call the exception crosses rewords it
  # with `stop/3`.
  #
  # `caller` says what made the call: `:library` for a library function or the
  # host calling a Lua function, `:native` for one calling a library function,
  # `{line, source}` or `:unknown` for a metamethod or the iterator of a `for`,
  # and `:none` when there was no such call. `floor` is how many call frames
  # there were when it was made. Frames are counted when an error of level 2 or
  # more is raised, and charged there.

  alias Lua.VM.Executor
  alias Lua.VM.Limits
  alias Lua.VM.State
  alias Lua.VM.Stdlib

  # The value `error` raises for `message`, and its `:error_level`: `nil` when
  # the message is never given a position. `position` is the line which is
  # running.
  def raised(message, level, position, %State{call_stack: stack}) when is_binary(message) and level > 1 do
    at = %{level: level, position: position, stack: stack, frames: length(stack)}
    {prefixed(message, at, 0, :none), at}
  end

  def raised(message, level, position, _state) when is_binary(message) and level != 0,
    do: {with_position(message, position), :first}

  def raised(message, _level, _position, _state), do: {message, nil}

  # What `raised/4` walks, for the caller to charge: the call frames, which a
  # level of 2 or more counts.
  def frames_walked(level, %State{call_stack: stack}) when level > 1, do: length(stack)
  def frames_walked(_level, _state), do: 0

  # Runs `fun`, which returns `{result, state}`, for a library function which
  # calls Lua without `Executor.call_function/3`.
  def from_library(state, fun) do
    fun.(state)
  catch
    :error, %{error_level: %{}} = error ->
      :erlang.raise(:error, stop(error, state.call_stack, :library), __STACKTRACE__)
  end

  # Called with each exception which leaves a call made with `entry` as its call
  # stack.
  def stop(%{error_level: %{} = at, value: message, lua_value: raised, state: state} = error, entry, caller) do
    value = prefixed(message, at, length(entry), caller)

    # Adding a prefix copies the message. It was charged where the error was
    # raised if the message had one there.
    state = if raised == message and value != message, do: Limits.charge!(state, byte_size(value)), else: state

    %{error | lua_value: value, state: state, error_level: nil}
  end

  def stop(error, _floor, _caller), do: error

  # Called with a `:first` exception which leaves a native function that a
  # library function called.
  def direct(error, callee) do
    if Stdlib.positioned?(callee), do: %{error | lua_value: error.value, error_level: nil}, else: error
  end

  defp prefixed(message, at, floor, caller), do: with_position(message, position(at, floor, caller))

  defp with_position(message, {line, source}) when is_integer(line) and is_binary(source),
    do: "#{source}:#{line}: #{message}"

  defp with_position(message, _position), do: message

  # Where the function at `level` is running, for a level of 2 or more: 2 is the
  # caller of the function which called `error`, and so on. A level that reaches
  # a library function or the host has no position. One that goes past a
  # metamethod, whose caller's line is not known, keeps the line of `error`.
  #
  # A library function which calls `error` itself is level 1, and level 2 is the
  # line which called it.
  defp position(%{level: 2, position: current}, _floor, :native), do: current
  defp position(_at, _floor, :native), do: {nil, nil}

  # A `{nil, _}` position is a native call inside a compiled closure whose line
  # is not known.
  defp position(%{level: 2, position: {nil, _} = current}, _floor, _caller), do: current
  defp position(%{position: {nil, _}}, _floor, _caller), do: {nil, nil}

  defp position(%{level: level, position: current, stack: stack, frames: frames}, floor, caller) do
    skipped = level - 2
    above = frames - floor

    cond do
      skipped < above ->
        [frame | _] = Enum.drop(stack, skipped)
        frame_position(frame, current)

      # The frames end at a function which something other than a script line
      # called.
      skipped == above and caller == :library ->
        {nil, nil}

      skipped == above and is_tuple(caller) ->
        caller

      caller != :none and skipped <= frames + 1 ->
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
end
