defmodule Lua.LoadApiScopeTest do
  use ExUnit.Case, async: true

  defmodule Docs do
    @moduledoc false
    use Lua.API, scope: "docs"

    deflua(two(_a, _b), do: true)

    deflua two_with_state(_a, _b), state do
      {true, state}
    end

    deflua(keywords(), do: [{"a", 1}])

    deflua state_alone(), state do
      state
    end

    deflua(unencodable(), do: self())

    deflua refuse() do
      runtime_exception!("not today")
    end

    @variadic true
    deflua refuse_variadic(_args), _state do
      runtime_exception!("not today")
    end

    deflua call(name), state do
      {Lua.call_function!(state, String.split(name, "."), []), state}
    end
  end

  setup do
    {:ok, lua: Lua.load_api(Lua.new(), Docs, scope: ["other"])}
  end

  defp host_message(lua, script) do
    error = assert_raise Lua.RuntimeException, fn -> Lua.eval!(lua, script) end
    Exception.message(error)
  end

  defp pcall_message(lua, script) do
    {[false, message], _} = Lua.eval!(lua, script)
    message
  end

  for {call, args} <- [two: "1", two_with_state: "1", refuse: "", refuse_variadic: ""] do
    test "#{call} names the loaded path to the host and to pcall", %{lua: lua} do
      expected = "Lua runtime error: other.#{unquote(call)}() failed, "

      assert host_message(lua, "return other.#{unquote(call)}(#{unquote(args)})") =~ expected
      assert pcall_message(lua, "return pcall(other.#{unquote(call)}, #{unquote(args)})") =~ expected
    end
  end

  # `pcall` sees "error in host function" for these, which names no path.
  for call <- ~w(keywords state_alone unencodable)a do
    test "#{call} names the loaded path to the host", %{lua: lua} do
      assert host_message(lua, "return other.#{unquote(call)}()") =~ "other.#{unquote(call)}() failed, "
      assert pcall_message(lua, "return pcall(other.#{unquote(call)})") == "error in host function"
    end
  end

  test "a module loaded without a path is named by the function alone" do
    lua = Lua.load_api(Lua.new(), Docs, scope: [])

    assert host_message(lua, "return two(1)") =~ "Lua runtime error: two() failed, "
    assert host_message(lua, "return refuse()") =~ "Lua runtime error: refuse() failed, "
  end

  test "an error from a nested call keeps the path of that call", %{lua: lua} do
    lua = Lua.load_api(lua, Docs)

    assert host_message(lua, "return other.call('docs.refuse')") =~ "docs.refuse() failed, not today"
    assert host_message(lua, "return docs.call('other.refuse')") =~ "other.refuse() failed, not today"
  end
end
