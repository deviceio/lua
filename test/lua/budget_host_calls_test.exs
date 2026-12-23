defmodule Lua.BudgetHostCallsTest do
  @moduledoc """
  Pins how `:max_instructions` counts work that crosses a host function or
  follows a metamethod chain.
  """
  use ExUnit.Case, async: true

  @budget_message "instruction budget exceeded"

  defp run(lua, code) do
    {results, _lua} = Lua.eval!(lua, code)
    results
  end

  describe "a host function that re-raises a failed call inside a new exception" do
    @script """
    for i = 1, 20 do
      pcall(host, function() for j = 1, 3000 do end error('x') end)
    end
    return 'finished'
    """

    defp host(rewrap) do
      Lua.set!(Lua.new(max_instructions: 5_000), [:host], fn [f], state ->
        rewrap.(f, state)
      end)
    end

    test "raise Lua.RuntimeException with the rescued exception keeps the count" do
      lua =
        host(fn f, state ->
          try do
            Lua.call_function!(state, f, [])
          rescue
            e -> raise Lua.RuntimeException, e
          end
        end)

      assert_raise Lua.RuntimeException, ~r/#{@budget_message}/, fn -> run(lua, @script) end
    end

    test "a hand-built wrapper around the rescued exception keeps the count" do
      lua =
        host(fn f, state ->
          try do
            Lua.call_function!(state, f, [])
          rescue
            e -> raise %Lua.RuntimeException{original: e}
          end
        end)

      assert_raise Lua.RuntimeException, ~r/#{@budget_message}/, fn -> run(lua, @script) end
    end

    test "raising the error call_function/3 returned keeps the count" do
      lua =
        host(fn f, state ->
          case Lua.call_function(state, f, []) do
            {:ok, results, state} -> {results, state}
            {:error, exception, _state} -> raise exception
          end
        end)

      assert_raise Lua.RuntimeException, ~r/#{@budget_message}/, fn -> run(lua, @script) end
    end

    test "raising the error of a nested eval that call_function/3 carried out keeps the count" do
      lua =
        host(fn _f, state ->
          fun = fn _args, state ->
            {_, state} = Lua.eval!(state, "for j = 1, 3000 do end error('x')")
            {[], state}
          end

          state = Lua.set!(state, [:inner], fun)

          case Lua.call_function(state, :inner, []) do
            {:ok, results, state} -> {results, state}
            {:error, exception, _state} -> raise exception
          end
        end)

      assert_raise Lua.RuntimeException, ~r/#{@budget_message}/, fn -> run(lua, @script) end
    end
  end
end
