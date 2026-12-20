defmodule Lua.CallFunctionBudgetTest do
  @moduledoc """
  A top-level `Lua.call_function/3` starts from a fresh `:max_instructions`
  budget, like `Lua.eval!/2`; a call made from inside a running evaluation
  keeps charging that evaluation's budget and depth.
  """
  use ExUnit.Case, async: true

  @source """
  function noop() end
  function loop10() for i = 1, 10 do end end
  function spin() while true do end end
  function recurse(f) return reenter(f, f) end
  """

  defp new_lua(opts) do
    lua =
      Lua.set!(Lua.new(opts), [:reenter], fn [function | args], lua ->
        Lua.call_function!(lua, function, args)
      end)

    {_, lua} = Lua.eval!(lua, @source)
    lua
  end

  defp thread_calls(lua, _name, 0, _args), do: {:ok, lua}

  defp thread_calls(lua, name, n, args) do
    case Lua.call_function(lua, name, args) do
      {:ok, _, lua} -> thread_calls(lua, name, n - 1, args)
      {:error, e, _} -> {:error, e, n}
    end
  end

  describe "top-level host calls" do
    test "5000 calls of a Lua function on one %Lua{} stay within a 1000 instruction budget" do
      assert {:ok, _} = thread_calls(new_lua(max_instructions: 1000), [:noop], 5000, [])
    end

    test "5000 calls of a native function stay within the budget" do
      assert {:ok, _} = thread_calls(new_lua(max_instructions: 1000), [:string, :lower], 5000, ["A"])
    end

    test "5000 calls of a function with a short loop stay within the budget" do
      assert {:ok, _} = thread_calls(new_lua(max_instructions: 1000), [:loop10], 5000, [])
    end

    test "call_function! starts fresh too" do
      lua =
        Enum.reduce(1..5000, new_lua(max_instructions: 1000), fn _, lua ->
          {_, lua} = Lua.call_function!(lua, [:loop10], [])
          lua
        end)

      assert %Lua{} = lua
    end

    test "a looping function still fails within one call" do
      lua = new_lua(max_instructions: 1000)
      assert {:error, %Lua.RuntimeException{} = e, lua} = Lua.call_function(lua, [:spin], [])
      assert Exception.message(e) =~ "instruction budget exceeded"
      assert {:ok, [], _} = Lua.call_function(lua, [:noop], [])
    end

    test "the flag is cleared after a call, so an eval after it is unaffected" do
      lua = new_lua(max_instructions: 1000)
      {:ok, _, lua} = Lua.call_function(lua, [:noop], [])
      refute lua.state.running
      {:error, _, lua} = Lua.call_function(lua, [:spin], [])
      refute lua.state.running
      assert {[3], _} = Lua.eval!(lua, "return 1 + 2")
    end
  end

  describe "calls from inside a running evaluation" do
    test "a host callback cannot extend the script's instruction budget" do
      lua = new_lua(max_instructions: 1000)

      assert_raise Lua.RuntimeException, ~r/instruction budget exceeded/, fn ->
        Lua.eval!(lua, "for i = 1, 5000 do reenter(noop) end")
      end
    end

    test "a host callback running a loop is charged to the script" do
      lua = new_lua(max_instructions: 1000)

      assert_raise Lua.RuntimeException, ~r/instruction budget exceeded/, fn ->
        Lua.eval!(lua, "for i = 1, 500 do reenter(loop10) end")
      end
    end

    test "a host callback cannot extend the script's call depth" do
      lua = new_lua(max_call_depth: 50)

      assert_raise Lua.RuntimeException, ~r/stack overflow/, fn ->
        Lua.eval!(lua, "return recurse(recurse)")
      end
    end

    test "the budget is fresh again for the next top-level call after an eval" do
      lua = new_lua(max_instructions: 1000)
      {_, lua} = Lua.eval!(lua, "for i = 1, 400 do reenter(noop) end")
      refute lua.state.running
      assert {:ok, _} = thread_calls(lua, [:noop], 5000, [])
    end

    test "the tally never goes down across failed pcalls" do
      lua = new_lua(max_instructions: 10_000)

      script = """
      for i = 1, 400 do
        pcall(function() for j = 1, 100 do end error("x") end)
      end
      """

      assert_raise Lua.RuntimeException, ~r/instruction budget exceeded/, fn -> Lua.eval!(lua, script) end
    end
  end
end
