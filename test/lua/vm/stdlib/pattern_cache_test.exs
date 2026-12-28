defmodule Lua.VM.Stdlib.PatternCacheTest do
  @moduledoc """
  Compiled patterns are kept in the state. What is kept is bounded: a script
  picks its patterns, so their number and their length must not.
  """

  use ExUnit.Case, async: true

  defp run(lua \\ Lua.new(), code) do
    {results, lua} = Lua.eval!(lua, code)
    {results, lua, lua.state.format_cache}
  end

  defp patterns(cache), do: for({{:pattern, pattern}, _} <- cache, do: pattern)

  test "a pattern is kept, and gives the same answers when it is used again" do
    code = ~S"""
    return string.find("key=value", "(%w+)=(%w+)")
    """

    {results, lua, cache} = run(code)
    assert results == [1, 9, "key", "value"]
    assert patterns(cache) == ["(%w+)=(%w+)"]

    assert {^results, _, ^cache} = run(lua, code)
  end

  test "a format and a pattern with the same text are two entries" do
    {results, _, cache} = run(~S|return string.format("a%d", 1), string.match("xa5", "a%d")|)

    assert results == ["a1", "a5"]
    assert Map.has_key?(cache, "a%d")
    assert Map.has_key?(cache, {:pattern, "a%d"})
  end

  test "patterns made up without end fill a bounded part of the cache" do
    {results, _, cache} =
      run(~S"""
      for i = 1, 2000 do assert(string.find("item" .. i, "m(" .. i .. ")") == 4) end
      return string.format("%d items", 2000)
      """)

    assert results == ["2000 items"]
    assert length(patterns(cache)) == 256
    assert Map.has_key?(cache, "%d items")
  end

  test "a long pattern works and is not kept" do
    {results, _, cache} =
      run(~S"""
      local long = string.rep("a", 1000)
      return string.find(long, long)
      """)

    assert results == [1, 1000]
    assert patterns(cache) == []
  end

  test "a pattern cut from a longer string does not keep that string alive" do
    {_, _, cache} =
      run(~S"""
      local long = string.rep("p", 1000000)
      return string.match("subject", string.sub(long, 1, 100))
      """)

    assert [pattern] = patterns(cache)
    assert :binary.referenced_byte_size(pattern) == 100
  end

  test "a spent budget stops the walk to the first possible start" do
    lua = [max_instructions: 100] |> Lua.new() |> Lua.set!([:subject], String.duplicate("x", 10_000_000))
    {:reductions, before} = Process.info(self(), :reductions)

    assert_raise Lua.RuntimeException, ~r/instruction/, fn ->
      Lua.eval!(lua, ~S|return string.find(subject, "a%d")|)
    end

    {:reductions, after_call} = Process.info(self(), :reductions)
    assert after_call - before < 1_000_000
  end
end
