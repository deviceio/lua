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

  describe "__index and __newindex chains" do
    @chain """
    local function chain(metamethod, depth)
      local t = {}
      for i = 1, depth do t = setmetatable({}, { [metamethod] = t }) end
      return t
    end
    """

    # Chain construction costs about 200 instructions; 100 accesses through 190
    # hops cost over 1,000 more when hops are charged.
    for {label, body} <- [
          {"an index", "local t = chain('__index', 190) for i = 1, 100 do local v = t.x end"},
          {"an integer index", "local t = chain('__index', 190) for i = 1, 100 do local v = t[1] end"},
          {"a method lookup", "local t = chain('__index', 190) for i = 1, 100 do pcall(function() t:x() end) end"},
          {"an assignment", "local t = chain('__newindex', 190) for i = 1, 100 do t.x = 1 end"},
          {"gsub with a table replacement", "local t = chain('__index', 190) string.gsub(string.rep('a', 100), 'a', t)"},
          {"table.unpack", "local t = chain('__index', 190) for i = 1, 50 do table.unpack(t, 1, 2) end"}
        ] do
      test "#{label} is charged per hop" do
        lua = Lua.new(max_instructions: 1_000)

        assert [false, message] = run(lua, @chain <> "return pcall(function() #{unquote(body)} end)")
        assert message =~ @budget_message
      end
    end

    test "a short chain costs nothing extra" do
      lua = Lua.new(max_instructions: 300)

      assert [true] =
               run(
                 lua,
                 @chain <>
                   "local t = chain('__index', 5) return pcall(function() for i = 1, 100 do local v = t.x end end)"
               )
    end

    test "a chain that never ends is charged for the hops it walked" do
      lua = Lua.new(max_instructions: 200)

      code = """
      local t = {}
      setmetatable(t, { __index = t })
      for i = 1, 100 do pcall(function() return t.x end) end
      return 'finished'
      """

      assert_raise Lua.RuntimeException, ~r/#{@budget_message}/, fn -> run(lua, code) end
    end
  end

  test "a small stdlib call is refused once the budget is spent" do
    lua = Lua.new(max_instructions: 100)

    code = """
    pcall(function() while true do end end)
    local found = string.find('abc', 'b')
    return found
    """

    assert_raise Lua.RuntimeException, ~r/#{@budget_message}/, fn -> run(lua, code) end
  end

  test "debug.traceback is charged for the text it builds" do
    lua = Lua.new(max_instructions: 5_000)

    code = """
    local function deep(n)
      if n > 0 then local v = deep(n - 1) return v end
      for i = 1, 100 do debug.traceback() end
    end
    deep(190)
    """

    assert_raise Lua.RuntimeException, ~r/#{@budget_message}/, fn -> run(lua, code) end
  end

  test "an error from a separate Lua.new/1 leaves the outer state intact" do
    lua =
      Lua.set!(Lua.new(), [:other], fn _args ->
        Lua.eval!(Lua.new(), "load('return 1') local x = os.exit()")
        []
      end)

    code = """
    local t = setmetatable({}, { __index = { kept = 1 } })
    local big = {}
    for i = 1, 50 do big[i] = {i} end
    local ok = pcall(other)
    return ok, t.kept, big[50][1]
    """

    assert [false, 1, 50] = run(lua, code)
  end
end
