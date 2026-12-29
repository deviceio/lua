defmodule Lua.NonFunctionCalleeTest do
  @moduledoc """
  Calling a value that is not a function from the host gives the Lua error
  "attempt to call a <type> value" (Lua 5.3 §3.4.10).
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
        assert message == "attempt to call a #{unquote(type)} value"
      end

      test "the host gets the Lua error for #{code}", %{lua: lua} do
        exception =
          assert_raise Lua.RuntimeException, fn -> Lua.eval!(lua, "return host.call(#{unquote(code)})") end

        assert Exception.message(exception) =~ "attempt to call a #{unquote(type)} value"
      end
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
