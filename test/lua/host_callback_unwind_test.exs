defmodule Lua.HostCallbackUnwindTest do
  @moduledoc """
  An error leaving nested `Lua.call_function!/3` host callbacks is wrapped once
  per level. Unwinding stays in proportion to the depth, and no level of the
  chain carries VM state out to the host.
  """
  use ExUnit.Case, async: true

  defmodule HostError do
    @moduledoc false
    defexception [:original]

    def message(_error), do: "host error"
  end

  defp lua do
    Lua.set!(Lua.new(), [:host], fn [callback], state -> Lua.call_function!(state, callback, []) end)
  end

  defp chunk(depth) do
    code = "function f(n) if n == 0 then error('boom') end host(function() f(n - 1) end) end f(#{depth})"
    {:ok, chunk} = Lua.parse_chunk(code)
    chunk
  end

  # Reductions count the work the process does, so the load on the machine does
  # not change them the way it changes elapsed time.
  defp reductions(fun) do
    fn ->
      {:reductions, before} = Process.info(self(), :reductions)
      fun.()
      {:reductions, later} = Process.info(self(), :reductions)
      later - before
    end
    |> Task.async()
    |> Task.await(:infinity)
  end

  defp raised(depth) do
    {lua, chunk} = {lua(), chunk(depth)}
    assert_raise Lua.RuntimeException, fn -> Lua.eval!(lua, chunk) end
  end

  defp unwind_reductions(depth), do: reductions(fn -> raised(depth) end)

  # The same recursion through a callback that uses the non-raising call and
  # wraps the error it gets back.
  defp rewrap_reductions(depth) do
    reductions(fn ->
      lua =
        Lua.set!(Lua.new(), [:host], fn [callback], state ->
          case Lua.call_function(state, callback, []) do
            {:ok, results, state} -> {results, state}
            {:error, error, _state} -> raise Lua.RuntimeException, error
          end
        end)

      assert_raise Lua.RuntimeException, fn -> Lua.eval!(lua, chunk(depth)) end
    end)
  end

  # Callbacks that alternate between the raising and the non-raising call, with a
  # table as the error: one holds its reference back and the other restores it.
  defp alternating_reductions(depth) do
    reductions(fn ->
      lua =
        Lua.set!(lua(), [:soft], fn [callback], state ->
          case Lua.call_function(state, callback, []) do
            {:ok, results, state} -> {results, state}
            {:error, error, _state} -> raise error
          end
        end)

      code = """
      function f(n)
        if n == 0 then error({}) end
        local call = n % 2 == 0 and host or soft
        call(function() f(n - 1) end)
      end
      f(#{depth})
      """

      assert_raise Lua.RuntimeException, fn -> Lua.eval!(lua, code) end
    end)
  end

  defp message_reductions(depth) do
    error = raised(depth)
    reductions(fn -> Exception.message(error) end)
  end

  defp chain(%{original: original} = exception), do: [exception | chain(original)]
  defp chain(exception) when is_exception(exception), do: [exception]
  defp chain(_term), do: []

  test "unwinding takes work in proportion to the depth of the callbacks" do
    shallow = unwind_reductions(500)
    deep = unwind_reductions(4000)

    # Eight times the depth: about 8 times the work when linear, 64 when quadratic.
    # Reductions leave out native work such as comparing two terms, so this is
    # not a bound on the elapsed time of the whole evaluation.
    assert deep < shallow * 20
  end

  test "unwinding through call_function/3 and a re-wrap takes work in proportion to the depth" do
    shallow = rewrap_reductions(500)
    deep = rewrap_reductions(4000)

    assert deep < shallow * 20
  end

  test "unwinding through both kinds of call takes work in proportion to the depth" do
    shallow = alternating_reductions(500)
    deep = alternating_reductions(4000)

    assert deep < shallow * 20
  end

  test "rendering the message takes work in proportion to the depth" do
    shallow = message_reductions(500)
    deep = message_reductions(8000)

    # Sixteen times the depth: about 16 times the work when linear, well over 50
    # when the message is copied at every level.
    assert deep < shallow * 30
  end

  test "the message is the raised error followed by the location of every level" do
    error = assert_raise Lua.RuntimeException, fn -> Lua.eval!(lua(), chunk(20)) end
    message = Exception.message(error)

    assert message =~ ~r/\ALua runtime error: boom( \(at -no-source-:1\)){20}\z/
  end

  test "no level of the wrapped exceptions carries VM state" do
    error = assert_raise Lua.RuntimeException, fn -> Lua.eval!(lua(), chunk(20)) end
    levels = chain(error)

    assert length(levels) > 20

    for level <- levels do
      refute Map.has_key?(level, :__lua_state__)
      refute Map.has_key?(level, :__lua_tally__)
      assert Map.get(level, :state) == nil
    end
  end

  defp hand_built(:literal, error, _state),
    do: raise(%Lua.RuntimeException{original: error, source: "plugin.lua", line: 7})

  defp hand_built(:nested_literal, error, _state),
    do: raise(%Lua.RuntimeException{original: %Lua.RuntimeException{original: error}})

  defp hand_built(:lua_error, error, state), do: raise(Lua.RuntimeException, {:lua_error, error, state})

  defp hand_built(:struct_update, error, _state), do: raise(%{error | original: error})

  defp hand_built(:host_exception, error, _state), do: raise(%Lua.RuntimeException{original: %HostError{original: error}})

  # A host function can put the exception it rescued from a nested evaluation,
  # which still holds the VM state, into an exception it builds by hand.
  for form <- [:literal, :nested_literal, :lua_error, :struct_update, :host_exception],
      script <- ["run('check()')", "host(function() run('check()') end)"] do
    test "no VM state reaches the host through #{form}, running #{script}" do
      lua =
        lua()
        |> Lua.put_private(:secret, "host-only-secret")
        |> Lua.set!([:check], fn _, _ -> raise Lua.RuntimeException, "bad input" end)
        |> Lua.set!([:run], fn [code], state ->
          try do
            Lua.eval!(state, code)
          rescue
            error in Lua.RuntimeException -> hand_built(unquote(form), error, state)
          end
        end)

      {[function], with_function} = Lua.eval!(lua, "return function() #{unquote(script)} end", decode: false)

      from_eval = assert_raise Lua.RuntimeException, fn -> Lua.eval!(lua, unquote(script)) end
      from_raising_call = assert_raise Lua.RuntimeException, fn -> Lua.call_function!(with_function, function, []) end
      assert {:error, from_call, _lua} = Lua.call_function(with_function, function, [])

      for error <- [from_eval, from_raising_call, from_call] do
        refute :erlang.term_to_binary(error) =~ "host-only-secret"
      end
    end
  end

  # The callee's error still holds what the host built into it: the callback
  # already has that state. It comes off when the outermost call ends.
  test "a hand-built chain from call_function/3 in a callback carries no VM state past the outermost call" do
    lua =
      lua()
      |> Lua.put_private(:secret, "host-only-secret")
      |> Lua.set!([:check], fn _, _ -> raise Lua.RuntimeException, "bad input" end)
      |> Lua.set!([:wrap], fn _, state ->
        try do
          Lua.eval!(state, "check()")
        rescue
          error in Lua.RuntimeException -> hand_built(:literal, error, state)
        end
      end)
      |> Lua.set!([:rewrap], fn [function], state ->
        {:error, error, _state} = Lua.call_function(state, function, [])
        raise Lua.RuntimeException, error
      end)

    script = "rewrap(function() wrap() end)"
    {[function], with_function} = Lua.eval!(lua, "return function() #{script} end", decode: false)

    from_eval = assert_raise Lua.RuntimeException, fn -> Lua.eval!(lua, script) end
    from_raising_call = assert_raise Lua.RuntimeException, fn -> Lua.call_function!(with_function, function, []) end
    assert {:error, from_call, _lua} = Lua.call_function(with_function, function, [])

    for error <- [from_eval, from_raising_call, from_call] do
      refute :erlang.term_to_binary(error) =~ "host-only-secret"
    end
  end
end
