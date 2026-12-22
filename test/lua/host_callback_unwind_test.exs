defmodule Lua.HostCallbackUnwindTest do
  @moduledoc """
  An error leaving nested `Lua.call_function!/3` host callbacks is wrapped once
  per level. Unwinding stays in proportion to the depth, and no level of the
  chain carries VM state out to the host.
  """
  use ExUnit.Case, async: true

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
end
