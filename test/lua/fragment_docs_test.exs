defmodule Lua.FragmentDocsTest do
  use ExUnit.Case, async: true

  import Lua, only: [sigil_LUA: 2]

  defmodule Greeter do
    @moduledoc false
    use Lua.API, scope: "greeter"

    @doc """
    Doubles a number.

    ```lua
    return greeter.double(2)
    ```
    """
    deflua double(n), state do
      {values, state} = Lua.eval!(state, ~LUA"return #{n} * 2")
      {values, state}
    end

    @doc "Returns the chunk's value."
    deflua answer(), state do
      {values, state} = Lua.eval!(state, ~LUA[return 42])
      {values, state}
    end

    @impl Lua.API
    def install(_lua, _scope, _data), do: ~LUA"installed = #{true}"
  end

  test "a module which uses ~LUA in its functions and install has its docs" do
    lua = Lua.load_api(Lua.new(), Greeter)

    assert Lua.docs(lua) == Lua.API.docs(Greeter)
    assert [answer, double] = Lua.docs(lua)
    assert answer.signature == "greeter.answer()"
    assert double.signature == "greeter.double(n)"
    assert double.examples == ["return greeter.double(2)\n"]

    assert {[4, 42, true], _} = Lua.eval!(lua, "return greeter.double(2), greeter.answer(), installed")
  end
end
