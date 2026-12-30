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
  # 1. A Lua-facing view in `RuntimeError.lua_value`: the encoded reason of a
  #    host function's `{:error, reason}`, tagged so that nil counts, or
  #    `error()`'s §6.1-prefixed string.
  # 2. Raw passthrough on KEY PRESENCE — `value: nil` (from `error()`) and
  #    `value: false` must match here so the boundary returns nil/false like
  #    PUC-Lua, never an `is_nil`-guarded fallthrough to the next clause.
  # 3. `ArgumentError` builds its message from individual fields and has no
  #    `:value` slot, so it gets its own clause that returns the raw
  #    `"bad argument #N to 'F' ..."` string — never the terminal-rendered
  #    `Exception.message/1` (ANSI + location header).
  alias Lua.VM.ArgumentError
  alias Lua.VM.AssertionError
  alias Lua.VM.Files
  alias Lua.VM.RuntimeError
  alias Lua.VM.State
  alias Lua.VM.TypeError

  @vm_errors [RuntimeError, AssertionError, TypeError, ArgumentError]

  @host_error_message "error in host function"
  @unplaced_value_message "error value was raised without the Lua state it belongs to; " <>
                            "to pass a value of this state to pcall, return {:error, value, lua}"

  @failed_call_message "it was made by a call that failed. To hand it on, make that call with " <>
                         "Lua.call_function/3 and return the state it gives you"

  # How many `:original` links `tally/2`, `raised_after/3` and
  # `forget_inner_states/2` follow. The library records the count and the state
  # on each wrapper it builds, so they only have to see past wrappers a host
  # built by hand, and a fixed bound keeps unwinding linear in the callback depth.
  @original_depth 4

  # How far down `restore/2` goes inside a running evaluation. A host function
  # that uses `call_function!/3` holds back what one using `call_function/3`
  # restores, so a chain that alternates between them is rewritten at every level.
  @restore_depth 128

  # What a script gets for a host failure whose own message it may not see.
  def host_error_message, do: @host_error_message

  def caught_value(exception), do: caught_value(exception, raised_for_script?(exception))

  defp caught_value(%module{} = vm_error, true) when module in @vm_errors, do: error_value(vm_error)

  # A Lua error that a host function let through keeps its value, as it does
  # through a C function in PUC-Lua. `leave_callback/3` and `disown/1` have
  # taken out of it any reference that is not this state's.
  defp caught_value(%Lua.RuntimeException{} = exception, true) do
    case raised_value(exception) do
      {:ok, value} -> value
      :message -> Exception.message(exception)
    end
  end

  defp caught_value(runtime_exception, true), do: Exception.message(runtime_exception)
  defp caught_value(_host_exception, false), do: @host_error_message

  defp raised_value(%Lua.RuntimeException{original: %Lua.RuntimeException{} = inner}), do: raised_value(inner)
  defp raised_value(%Lua.RuntimeException{kind: nil}), do: :message
  # Only an exception that kept its state gets this far with a reference, so
  # the state the script goes on with holds it.
  defp raised_value(%Lua.RuntimeException{value: value}), do: {:ok, restored(value)}

  defp reference?({tag, _}) when tag in [:tref, :udref, :native_func], do: true
  defp reference?({tag, _, _}) when tag in [:lua_closure, :compiled_closure], do: true
  defp reference?(_), do: false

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

  # A protected call hands a script or a host the error value along with the
  # state it continues with. A host can raise a reference out of a state it then
  # drops, and the id would go to the next table made, so say so instead.
  def resolvable({:tref, id}, _state) when id < 0,
    do: "error value is a table that is not in this Lua state: " <> @failed_call_message

  def resolvable({:udref, id}, _state) when id < 0,
    do: "error value is userdata that is not in this Lua state: " <> @failed_call_message

  def resolvable({:tref, id} = value, %State{tables: tables}) do
    if is_map_key(tables, id), do: value, else: "error value is a table that is not in this Lua state"
  end

  def resolvable({:udref, id} = value, %State{userdata: userdata}) do
    if is_map_key(userdata, id), do: value, else: "error value is userdata that is not in this Lua state"
  end

  def resolvable(value, _state), do: value

  # `Lua.call_function!/3` and `Lua.eval!/2` raise without the state of the run
  # that failed, so a table or userdata that run made is in no state the caller
  # holds. Its id is still free there, and the caller's state would give it to
  # the next thing it makes. Ids below zero are never given out: under one, the
  # reference names nothing wherever it is taken. `restore/1` and
  # `caught_value/1` undo this where the failed run's state is carried on.
  #
  # Both walk down the chain of wrapped exceptions. Inside a running evaluation
  # each one is marked with what is at or below it, `{newest, held?}`: the highest
  # id still named, and whether anything is held back. A later walk stops at a
  # mark that leaves it nothing to do, which is what keeps unwinding linear in
  # the callback depth.
  def hold_back(exception, %State{next_id: next_id, running: inside?}), do: hold(exception, next_id, inside?)

  # For a caller that is handed the state along with the exception. The outermost
  # call takes the whole chain. A call inside a running evaluation stops after
  # `@restore_depth` links, which keeps unwinding linear in the callback depth.
  def restore(exception, %State{running: true}), do: unhold(exception, true, @restore_depth)
  def restore(exception, %State{}), do: unhold(exception, false, :all)

  # A VM exception that already refers to something held back was raised with a
  # reference rescued from an earlier failure: `error(e.value)`, say. Nothing
  # holds what it named, so it must not be restored with what this failure made.
  def forfeit(%module{} = exception) when module in @vm_errors, do: replace_references(exception, &forfeited/1)
  def forfeit(exception), do: exception

  defp held_back({tag, id}, next_id) when tag in [:tref, :udref] and id >= next_id, do: {tag, -id - 1}
  defp held_back(value, _next_id), do: value

  defp restored({tag, id}) when tag in [:tref, :udref] and id < 0, do: {tag, -id - 1}
  defp restored(value), do: value

  defp forfeited({tag, id} = reference) when tag in [:tref, :udref] and id < 0, do: resolvable(reference, nil)
  defp forfeited(value), do: value

  defp hold(%{__lua_refs__: {newest, _}} = exception, next_id, _inside?) when newest < next_id, do: exception

  defp hold(exception, next_id, inside?) do
    {exception, below} =
      case exception do
        %{original: original} when is_exception(original) ->
          original = hold(original, next_id, inside?)
          {%{exception | original: original}, Map.get(original, :__lua_refs__, {-1, false})}

        _ ->
          {exception, {-1, false}}
      end

    exception = replace_references(exception, &held_back(&1, next_id))
    if inside?, do: mark(exception, below), else: exception
  end

  # Inside a running evaluation the marks stay for the next walk, so an exception
  # with nothing held below it is left alone. The outermost call removes them.
  defp unhold(%{__lua_refs__: {_, false}} = exception, true, _depth), do: exception

  defp unhold(exception, inside?, depth) do
    {exception, below} =
      case exception do
        %{original: original} when is_exception(original) and depth != 0 ->
          original = unhold(original, inside?, if(depth == :all, do: :all, else: depth - 1))
          {%{exception | original: original}, Map.get(original, :__lua_refs__, {-1, false})}

        # Past the bound, what is below is left as it is, and so is its mark.
        %{original: original} when is_exception(original) ->
          {exception, Map.get(original, :__lua_refs__, {-1, false})}

        _ ->
          {exception, {-1, false}}
      end

    exception = replace_references(exception, &restored/1)
    if inside?, do: mark(exception, below), else: Map.delete(exception, :__lua_refs__)
  end

  # Records on an exception what it and those below it name.
  defp mark(exception, {newest, held?}) do
    ids =
      case exception do
        %module{} when module == Lua.RuntimeException or module in @vm_errors ->
          [named_id(Map.get(exception, :value)), named_id(Map.get(exception, :lua_value))]

        _ ->
          []
      end

    refs =
      Enum.reduce(ids, {newest, held?}, fn
        nil, refs -> refs
        id, {newest, _} when id < 0 -> {newest, true}
        id, {newest, held?} -> {max(newest, id), held?}
      end)

    Map.put(exception, :__lua_refs__, refs)
  end

  # The id of the table or userdata that `replace_references/2` would be given.
  defp named_id({:encoded_reason, seen}), do: named_id(seen)
  defp named_id({tag, id}) when tag in [:tref, :udref], do: id
  defp named_id(_), do: nil

  # Whether an exception already carries an instruction count. The key is not a
  # field of any exception struct, so this asks through `:maps`: the type checker
  # takes `is_map_key/2` on a struct to be false for an undeclared key.
  def tallied?(exception), do: :maps.is_key(:__lua_tally__, exception)

  # An error leaving a call back into a running evaluation (`Lua.eval!/2` or
  # `Lua.call_function!/3` inside a host function) is re-wrapped, and the
  # native call site outside it only knows the count and the heap from before
  # the callback. Both travel on the wrapper. The state is behind a function so
  # that a host which logs the wrapper does not print the heap.
  def carry_over(wrapper, cause, %State{running: true}) do
    wrapper = Map.put(wrapper, :__lua_tally__, tally(cause))

    case raised_state(cause) do
      nil -> wrapper
      raised -> wrapper |> Map.put(:__lua_nested__, fn -> raised end) |> forget_inner_states(@original_depth)
    end
  end

  def carry_over(wrapper, _cause, _state), do: wrapper

  # The wrapper's state is the latest, and one is enough: copying the exception
  # to another process would repeat the heap for each one left underneath.
  defp forget_inner_states(%{original: %_{} = original} = wrapper, depth) when depth > 0 do
    %{wrapper | original: forget_inner_states(Map.delete(original, :__lua_nested__), depth - 1)}
  end

  defp forget_inner_states(wrapper, _depth), do: wrapper

  # A reference in an error value is a bare id, which names something else in
  # another state, or in a copy of this one that went its own way. So it stays in
  # an exception leaving a host function only when the exception carries a state
  # marked with `mark`, the one that function was handed: what was raised there
  # continues from it, and so does the script. Every other exception is disowned.
  def leave_callback(exception, mark, %State{cold: %{callback_mark: outer}}) do
    case raised_after(exception, mark, @original_depth) do
      nil -> disown(exception)
      raised -> put_raised(exception, %{raised | cold: %{raised.cold | callback_mark: outer}})
    end
  end

  # A host function can turn a `throw` or an `exit` that stopped Lua further in
  # into an exception. The stack trace then still holds the state of that Lua,
  # see `Lua.VM.Files.carry/4`. An exception with no state of its own takes the
  # files from there, onto `state`, the one the host function was handed and that
  # Lua started from. One that has a state keeps that state's files: it comes
  # from another run, which has other objects at the same ids. Either way the
  # trace gives the files up: what is left to save is in one place, and is saved
  # once. Only the files: the rest of what that Lua did is dropped, as it is when
  # the state has no file system.
  def adopt_carried(exception, stacktrace, mark, %State{} = state) do
    case Files.carried(stacktrace) do
      {%{mark: ^mark} = newer, rest} ->
        case raised_state(exception) do
          nil -> {put_raised(exception, Files.adopt(state, newer)), rest}
          _ -> {exception, rest}
        end

      {_, rest} ->
        {exception, rest}
    end
  end

  # Takes every reference and every state out of an exception and those it
  # wraps. A host function that was handed no state can show nothing about what
  # it raises, so all of it goes through here. The walk down `:original` stops at
  # an exception already disowned, which keeps unwinding linear in the callback
  # depth. `message` takes the place of an error value that was a reference.
  def disown(exception, message \\ @unplaced_value_message) do
    exception
    |> replace_references(&own_value(&1, message))
    |> forget_state()
    |> disown_original(message)
    |> Map.put(:__lua_disowned__, true)
  end

  defp replace_references(%module{} = exception, fun) when module == Lua.RuntimeException or module in @vm_errors do
    exception
    |> Map.replace_lazy(:value, fun)
    |> Map.replace_lazy(:lua_value, fn
      {:encoded_reason, seen} -> {:encoded_reason, fun.(seen)}
      value -> fun.(value)
    end)
  end

  defp replace_references(exception, _fun), do: exception

  defp own_value(value, message), do: if(reference?(value), do: message, else: value)

  # The instruction count stays: the work was done, whosever state it was.
  defp forget_state(exception) do
    case_result =
      case tally(exception) do
        0 -> exception
        count -> Map.put(exception, :__lua_tally__, count)
      end

    case_result
    |> Map.drop([:__lua_nested__, :__lua_state__])
    |> clear_state()
  end

  defp disown_original(%{original: %{__lua_disowned__: true}} = exception, _message), do: exception

  defp disown_original(%{original: original} = exception, message) when is_exception(original),
    do: %{exception | original: disown(original, message)}

  defp disown_original(exception, _message), do: exception

  defp raised_after(exception, mark, depth) do
    case {raised_state(exception), exception} do
      {%State{cold: %{callback_mark: ^mark}} = raised, _} ->
        raised

      {_, %{__lua_nested__: nested}} ->
        case nested.() do
          %State{cold: %{callback_mark: ^mark}} = raised -> raised
          _ -> nil
        end

      {_, %{original: original}} when is_exception(original) and depth > 0 ->
        raised_after(original, mark, depth - 1)

      _ ->
        nil
    end
  end

  # `:state` where the call sites outside would otherwise fill it with their
  # own, `:__lua_state__` where a host's exception uses the field for itself.
  defp put_raised(%{state: nil} = exception, raised), do: %{exception | state: raised}
  defp put_raised(%{state: %State{}} = exception, raised), do: %{exception | state: raised}
  defp put_raised(exception, raised), do: Map.put(exception, :__lua_state__, raised)

  # The state an exception carries is for unwinding inside the library. It holds
  # everything the script and the host keep in the VM, so it comes off any
  # exception before that exception is handed to the host.
  def strip_state(term), do: strip(term, :all)

  # For an error that is still inside a running evaluation: stops at the first
  # `Lua.RuntimeException`. Walking the whole chain at every level of nested
  # host callbacks would take time with the square of the depth, so the
  # outermost call walks it once, with `strip_state/1`. A host can build a chain
  # that carries state anywhere, so that walk cannot stop early.
  # What `carry_over/3` already recorded stays, so a host function that raises a
  # new exception around this one does not lose it.
  def strip_outer_state(%{} = exception),
    do: Map.merge(strip(exception, :outer), Map.take(exception, [:__lua_tally__, :__lua_nested__]))

  def strip_outer_state(term), do: strip(term, :outer)

  defp strip(%_{} = exception, depth) do
    exception
    |> Map.drop([:__lua_state__, :__lua_tally__, :__lua_nested__])
    |> forget_marks(depth)
    |> forget_disowned(depth)
    |> clear_state()
    |> strip_original(depth)
  end

  defp strip(term, _depth), do: term

  # Only unwinding reads the mark `disown/1` leaves. The outermost call takes it
  # off; before that, a host function which rescues an error can find the key on
  # `:original`, as it can the other keys used for unwinding.
  defp forget_disowned(exception, :all), do: Map.delete(exception, :__lua_disowned__)
  defp forget_disowned(exception, :outer), do: exception

  # The marks of `hold/3` and `unhold/2` are for the levels inside a running evaluation.
  defp forget_marks(exception, :all), do: Map.delete(exception, :__lua_refs__)
  defp forget_marks(exception, :outer), do: exception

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

  defp tally(exception, depth \\ @original_depth) do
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

  def error_value(%{lua_value: {:encoded_reason, seen}}), do: seen
  def error_value(%{lua_value: lv}) when not is_nil(lv), do: lv
  def error_value(%{value: value}), do: value
  def error_value(%ArgumentError{} = e), do: ArgumentError.raw_message(e)
end
