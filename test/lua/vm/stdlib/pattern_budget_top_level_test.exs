defmodule Lua.VM.Stdlib.PatternBudgetTopLevelTest do
  @moduledoc """
  Pins how native-work charges (patterns, element ranges) agree with the
  per-top-level-call budget reset and the `:infinity` fast path of
  `Lua.call_function/3`.
  """
  use ExUnit.Case, async: true

  @source """
  function small_find() return string.find("hello world", "wor") end
  function bomb() return string.find(string.rep("a", 5000), ".-.-.-.-.-.-.-.-b") end
  function wide() return #string.rep("ab", 50000):gsub("%w", "x") end
  """

  defp new_lua(opts) do
    {_, lua} = Lua.eval!(Lua.new(opts), @source)
    lua
  end

  defp thread_calls(lua, _name, 0), do: {:ok, lua}

  defp thread_calls(lua, name, n) do
    case Lua.call_function(lua, name, []) do
      {:ok, _, lua} -> thread_calls(lua, name, n - 1)
      {:error, e, _} -> {:error, e, n}
    end
  end

  test "5000 top-level calls that each run a small string.find stay within a finite budget" do
    assert {:ok, _} = thread_calls(new_lua(max_instructions: 1000), [:small_find], 5000)
  end

  test "one call running an exponential pattern is still refused" do
    lua = new_lua(max_instructions: 10_000)
    assert {:error, %Lua.RuntimeException{} = e, _} = Lua.call_function(lua, [:bomb], [])
    assert Exception.message(e) =~ "instruction budget exceeded"
  end

  test "a refused native-heavy call does not poison the next top-level call" do
    lua = new_lua(max_instructions: 10_000)
    assert {:error, _, lua} = Lua.call_function(lua, [:bomb], [])
    assert {:ok, [7, 9], _} = Lua.call_function(lua, [:small_find], [])
  end

  test "with :infinity nothing is charged or refused" do
    lua = new_lua(max_instructions: :infinity)
    assert {:ok, [100_000 | _], lua} = Lua.call_function(lua, [:wide], [])
    assert lua.state.instruction_count == 0
    assert {:ok, _} = thread_calls(lua, [:small_find], 5000)
  end
end
