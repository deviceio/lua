defmodule Lua.VM.ProtectedCall do
  @moduledoc false

  # The Lua-facing error value handed back at a protected-call boundary
  # (`pcall`/`xpcall`, and `Lua.call_function/3`), per §6.1: the raised value
  # passes through verbatim.
  #
  # `caught_value/1` replaces host exception messages, which can quote host
  # data, with `"error in host function"`.
  #
  # `error_value/1` clause ordering is load-bearing:
  # 1. `error()`'s §6.1-prefixed string view (`RuntimeError.lua_value`).
  # 2. Raw passthrough on KEY PRESENCE — `value: nil` (from `error()`) and
  #    `value: false` must match here so the boundary returns nil/false like
  #    PUC-Lua, never an `is_nil`-guarded fallthrough to the next clause.
  # 3. `ArgumentError` builds its message from individual fields and has no
  #    `:value` slot, so it gets its own clause that returns the raw
  #    `"bad argument #N to 'F' ..."` string — never the terminal-rendered
  #    `Exception.message/1` (ANSI + location header).
  alias Lua.VM.ArgumentError
  alias Lua.VM.AssertionError
  alias Lua.VM.RuntimeError
  alias Lua.VM.State
  alias Lua.VM.TypeError

  @vm_errors [RuntimeError, AssertionError, TypeError, ArgumentError]

  @host_error_message "error in host function"

  # How many `:original` links `tally/2` follows. The library records the count
  # on each wrapper it builds, so it only has to see past wrappers a host built
  # by hand, and a fixed bound keeps unwinding linear in the callback depth.
  @tally_depth 4

  def caught_value(exception), do: caught_value(exception, raised_for_script?(exception))

  defp caught_value(%module{} = vm_error, true) when module in @vm_errors, do: error_value(vm_error)
  defp caught_value(runtime_exception, true), do: Exception.message(runtime_exception)
  defp caught_value(_host_exception, false), do: @host_error_message

  defp raised_for_script?(%module{}) when module in @vm_errors, do: true

  defp raised_for_script?(%Lua.RuntimeException{original: original}) when is_exception(original),
    do: raised_for_script?(original)

  defp raised_for_script?(%Lua.RuntimeException{}), do: true
  defp raised_for_script?(_host_exception), do: false

  # The state a protected call continues with: its own control state, plus
  # the heap and instruction tally at the raise. Budget spent before an error
  # stays spent, whatever kind of exception carried it.
  def unwind(%State{} = entry, exception) do
    state = State.unwind_to(entry, raised_state(exception))
    %{state | instruction_count: max(state.instruction_count, tally(exception))}
  end

  # An error leaving a call back into a running evaluation (`Lua.eval!/2` or
  # `Lua.call_function!/3` inside a host function) is re-wrapped, and the
  # native call site outside it only knows the count from before the callback.
  def keep_tally(wrapper, cause, %State{running: true}), do: Map.put(wrapper, :__lua_tally__, tally(cause))
  def keep_tally(wrapper, _cause, _state), do: wrapper

  # The state an exception carries is for unwinding inside the library. It holds
  # everything the script and the host keep in the VM, so it comes off any
  # exception before that exception is handed to the host.
  def strip_state(term), do: strip(term, :all)

  # For an error that is still inside a running evaluation: stops at the first
  # `Lua.RuntimeException`. Walking the whole chain at every level of nested
  # host callbacks would take time with the square of the depth, so the
  # outermost call walks it once, with `strip_state/1`. A host can build a chain
  # that carries state anywhere, so that walk cannot stop early.
  # An instruction tally already recorded by `keep_tally/3` stays, so a host
  # function that raises a new exception around this one does not lose it.
  def strip_outer_state(%{__lua_tally__: count} = exception), do: Map.put(strip(exception, :outer), :__lua_tally__, count)

  def strip_outer_state(term), do: strip(term, :outer)

  defp strip(%_{} = exception, depth) do
    exception
    |> Map.drop([:__lua_state__, :__lua_tally__])
    |> clear_state()
    |> strip_original(depth)
  end

  defp strip(term, _depth), do: term

  defp clear_state(%{state: %State{}} = exception), do: %{exception | state: nil}
  defp clear_state(exception), do: exception

  defp strip_original(%Lua.RuntimeException{} = exception, :outer), do: exception

  defp strip_original(%{original: original} = exception, depth) when is_exception(original),
    do: %{exception | original: strip(original, depth)}

  defp strip_original(exception, _depth), do: exception

  # `:state` is the VM's snapshot on its own exceptions. `:__lua_state__` is
  # what the executor attaches to every other exception.
  defp raised_state(%{state: %State{} = state}), do: state
  defp raised_state(%{__lua_state__: %State{} = state}), do: state
  defp raised_state(_), do: nil

  defp tally(exception, depth \\ @tally_depth) do
    exception
    |> Map.take([:state, :__lua_state__])
    |> Enum.reduce(carried_tally(exception, depth), fn
      {_key, %State{instruction_count: count}}, acc -> max(count, acc)
      _other, acc -> acc
    end)
  end

  # A host function can rescue the error of a call and raise a new exception
  # around it, so the count may sit further down the `:original` chain. A
  # `:__lua_tally__` already covers everything below it, which ends the walk.
  defp carried_tally(%{__lua_tally__: count}, _depth), do: count

  defp carried_tally(%{original: original}, depth) when is_exception(original) and depth > 0,
    do: tally(original, depth - 1)

  defp carried_tally(_exception, _depth), do: 0

  def error_value(%{lua_value: lv}) when not is_nil(lv), do: lv
  def error_value(%{value: value}), do: value
  def error_value(%ArgumentError{} = e), do: ArgumentError.raw_message(e)
end
