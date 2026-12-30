defmodule Lua.HostRaisedValuesTest do
  @moduledoc """
  A host function can raise any exception the library defines, with any Elixir
  term inside. A script only ever gets Lua values out of them.
  """
  use ExUnit.Case, async: true

  alias Lua.VM.ArgumentError
  alias Lua.VM.AssertionError
  alias Lua.VM.InternalError
  alias Lua.VM.RuntimeError
  alias Lua.VM.TypeError

  @refused "error value raised by a host function is not a Lua value"

  @foreign [:atom, :map, :struct, :tuple, :list, :pid, :reference, :function]

  defp foreign(:atom), do: :boom
  defp foreign(:map), do: %{token: "secret"}
  defp foreign(:struct), do: URI.parse("http://user:secret@host")
  defp foreign(:tuple), do: {:db, "secret"}
  defp foreign(:list), do: ["secret"]
  defp foreign(:pid), do: self()
  defp foreign(:reference), do: make_ref()
  defp foreign(:function), do: fn -> "secret" end

  @forms [
    pcall: "local ok, e = pcall(boom) return ok, type(e), e",
    xpcall: "local ok, e = xpcall(boom, function(e) return e end) return ok, type(e), e",
    nested:
      "local ok, e = pcall(function() local t = setmetatable({}, {__index = boom}) return t.x end) return ok, type(e), e",
    host_callback: "local ok, e = pcall(through, boom) return ok, type(e), e"
  ]

  defp lua(raiser) do
    Lua.new()
    |> Lua.set!([:boom], fn _args -> raiser.() end)
    |> Lua.set!([:through], fn [function], state ->
      {state |> Lua.call_function!(function, []) |> elem(0), state}
    end)
  end

  defp run(raiser, code) do
    {results, _lua} = Lua.eval!(lua(raiser), code)
    results
  end

  for module <- [RuntimeError, TypeError, AssertionError],
      kind <- @foreign,
      {form, code} <- @forms do
    test "#{inspect(module)} with a #{kind} through #{form}" do
      term = foreign(unquote(kind))

      assert run(fn -> raise unquote(module), value: term end, unquote(code)) == [false, "string", @refused]
    end
  end

  test "the host still reads the raw term off an error that was not caught" do
    lua = lua(fn -> raise RuntimeError, value: {:db, "secret"} end)

    error = assert_raise Lua.RuntimeException, fn -> Lua.eval!(lua, "boom()") end
    assert error.value == {:db, "secret"}

    assert {:error, %Lua.RuntimeException{value: {:db, "secret"}}, _lua} = Lua.call_function(lua, [:boom], [])
  end

  test "Lua values pass through as they are" do
    for {value, code_type} <- [{nil, "nil"}, {false, "boolean"}, {12, "number"}, {"text", "string"}] do
      for module <- [RuntimeError, TypeError, AssertionError] do
        assert [false, ^code_type, ^value] =
                 run(fn -> raise module, value: value end, "local ok, e = pcall(boom) return ok, type(e), e")
      end
    end
  end

  test "a lua_value that is not a Lua value is refused too" do
    raiser = fn -> raise RuntimeError, value: "fine", lua_value: %{token: "secret"} end

    assert run(raiser, "return pcall(boom)") == [false, @refused]
  end

  test "a wrapper a host built by hand around a raw term is refused" do
    raiser = fn -> raise Lua.RuntimeException, RuntimeError.exception(value: %{token: "secret"}) end

    assert run(raiser, "return pcall(boom)") == [false, @refused]
  end

  test "InternalError is a host failure, whatever it carries" do
    raiser = fn -> raise InternalError, value: %{token: "secret"} end

    assert run(raiser, "return pcall(boom)") == [false, "error in host function"]
  end

  for field <- [:function_name, :arg_num, :expected, :got, :details] do
    test "ArgumentError with a term that has no text in #{field}" do
      for term <- [%{token: "secret"}, {:db, "secret"}, self(), ["secret", :x]] do
        opts = Keyword.merge([function_name: "f", arg_num: 1, expected: "number", got: "nil"], [{unquote(field), term}])
        raiser = fn -> raise ArgumentError, opts end

        assert [false, message] = run(raiser, "return pcall(boom)")
        assert message =~ "bad argument"
        refute message =~ "secret"

        error = assert_raise Lua.RuntimeException, fn -> Lua.eval!(lua(raiser), "boom()") end
        assert is_binary(Exception.message(error))
        assert is_binary(Lua.format_exception(error))
      end
    end
  end

  test "ArgumentError still renders text, atoms, numbers and charlists" do
    raiser = fn -> raise ArgumentError, function_name: :f, arg_num: 2, expected: ~c"number", got: 1.5 end

    assert run(raiser, "return pcall(boom)") == [false, "bad argument #2 to 'f' (number expected, got 1.5)"]
  end
end
