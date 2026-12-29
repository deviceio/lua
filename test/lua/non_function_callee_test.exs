defmodule Lua.NonFunctionCalleeTest do
  @moduledoc """
  Calling a value that is not a function from the host gives the Lua error
  "attempt to call a <type> value" (Lua 5.3 §3.4.10), and names the host
  function which made the call.
  """
  use ExUnit.Case, async: true

  defmodule Host do
    @moduledoc false
    use Lua.API, scope: "host"

    deflua call(callee), state do
      Lua.call_function!(state, callee, [])
    end
  end

  @values [
    {"nil", "nil"},
    {"true", "boolean"},
    {"false", "boolean"},
    {"42", "number"},
    {"1.5", "number"},
    {"math.huge", "number"},
    {"-math.huge", "number"},
    {"0/0", "number"},
    {"{}", "table"}
  ]

  setup do
    %{lua: Lua.load_api(Lua.new(), Host)}
  end

  describe "a host function that calls what the script passed" do
    for {code, type} <- @values do
      test "pcall catches the Lua error for #{code}", %{lua: lua} do
        assert {[false, message], _lua} = Lua.eval!(lua, "return pcall(host.call, #{unquote(code)})")
        assert message == "attempt to call a #{unquote(type)} value (in host function 'host.call')"
      end

      test "the host gets the Lua error for #{code}", %{lua: lua} do
        exception =
          assert_raise Lua.RuntimeException, fn -> Lua.eval!(lua, "return host.call(#{unquote(code)})") end

        assert Exception.message(exception) ==
                 "Lua runtime error: attempt to call a #{unquote(type)} value (in host function 'host.call') (at <eval>:1)"
      end
    end
  end

  describe "where the error points" do
    test "the call stack holds the host function and the Lua frames around it", %{lua: lua} do
      script = """
      local function f()
        host.call(42)
      end
      f()
      """

      exception = assert_raise Lua.RuntimeException, fn -> Lua.eval!(lua, script) end

      assert [%{name: "host.call", source: "<eval>", line: 2}, {"<eval>", 4, {:local, "f"}}] = exception.call_stack

      report = Lua.format_exception(exception)
      assert report =~ "<eval>:2: in function 'host.call'"
      assert report =~ "<eval>:4: in function 'f'"
    end

    test "a name which is not defined", %{lua: lua} do
      assert {[false, message], _lua} = Lua.eval!(lua, "return pcall(host.call, 'nope')")
      assert message == "attempt to call a nil value (global 'nope') (in host function 'host.call')"
    end

    test "the innermost host function is named", %{lua: lua} do
      lua = Lua.set!(lua, [:outer], fn [callee], state -> Lua.call_function!(state, callee, []) end)

      assert {[false, message], _lua} = Lua.eval!(lua, "return pcall(outer, function() host.call(42) end)")
      assert message == "attempt to call a number value (in host function 'host.call')"
    end

    test "a host function that raises the error again is still named" do
      lua =
        Lua.set!(Lua.new(), [:again], fn [callee], state ->
          try do
            Lua.call_function!(state, callee, [])
          rescue
            e in Lua.RuntimeException -> raise Lua.RuntimeException, e
          end
        end)

      assert {[false, message], _lua} = Lua.eval!(lua, "return pcall(again, 42)")
      assert message == "attempt to call a number value (in host function 'again')"
    end

    test "a function held in a value is not given the value's name" do
      lua = Lua.set!(Lua.new(), [:t], %{f: fn _, state -> Lua.call_function!(state, 42, []) end})

      assert {[false, message], _lua} = Lua.eval!(lua, "return pcall(t.f)")
      assert message == "attempt to call a number value (in a host function)"
    end

    test "a call written in Lua names no host function", %{lua: lua} do
      lua = Lua.set!(lua, [:run], fn [callee], state -> Lua.call_function!(state, callee, []) end)

      assert {[false, message], _lua} = Lua.eval!(lua, "return pcall(run, function() local x; x() end)")
      assert message =~ "attempt to call a nil value (local 'x')"
      refute message =~ "host function"
    end

    test "a call made by the host outside any script names no host function" do
      assert {:error, exception, _lua} = Lua.call_function(Lua.new(), 42, [])
      assert exception.value == "attempt to call a number value"
      assert exception.call_stack == []
    end
  end

  describe "a callee that is a value rather than a name" do
    for {value, type} <- [
          {nil, "nil"},
          {true, "boolean"},
          {false, "boolean"},
          {42, "number"},
          {1.5, "number"},
          {:inf, "number"},
          {:neg_inf, "number"},
          {:nan, "number"}
        ] do
      test "call_function/3 returns the error for #{inspect(value)}" do
        assert {:error, %Lua.RuntimeException{kind: :type} = exception, %Lua{}} =
                 Lua.call_function(Lua.new(), unquote(value), [])

        assert exception.value == "attempt to call a #{unquote(type)} value"
      end

      test "call_function!/3 raises the error for #{inspect(value)}" do
        assert_raise Lua.RuntimeException, ~r/attempt to call a #{unquote(type)} value/, fn ->
          Lua.call_function!(Lua.new(), unquote(value), [])
        end
      end
    end

    test "a function named like a special number is still called by name" do
      {_, lua} = Lua.eval!(Lua.new(), "function inf() return 'called' end")

      assert {:ok, ["called"], _lua} = Lua.call_function(lua, :inf, [])
    end
  end
end
