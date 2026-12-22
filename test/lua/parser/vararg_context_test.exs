defmodule Lua.Parser.VarargContextTest do
  use ExUnit.Case, async: true

  alias Lua.Parser

  # Lua 5.3 §3.4.11: `...` is only legal in a vararg function (one whose
  # parameter list ends in `...`) and in the main chunk, which is vararg.
  @message "cannot use '...' outside a vararg function near '...'"

  defp syntax_error(code) do
    assert {:error, [error]} = Parser.parse_structured(code)
    error
  end

  describe "rejected" do
    test "local function without a vararg parameter" do
      error = syntax_error("local function f()\n  return select('#', ...)\nend\n")

      assert error.message == @message
      assert error.position.line == 2
    end

    test "method declaration" do
      error = syntax_error("local t = {}\n\nfunction t:m()\n  return ...\nend\n")

      assert error.message == @message
      assert error.position.line == 4
    end

    test "anonymous function with named parameters" do
      error = syntax_error("local f = function(a, b)\n  local x = 1\n  return x, ...\nend\n")

      assert error.message == @message
      assert error.position.line == 3
    end

    test "global function declaration, inside a table constructor" do
      error = syntax_error("function g()\n  local t = {...}\nend\n")

      assert error.message == @message
      assert error.position.line == 2
    end

    test "non-vararg function nested in a vararg function" do
      code = """
      local function outer(...)
        local function inner()
          return ...
        end
        return inner
      end
      """

      error = syntax_error(code)

      assert error.message == @message
      assert error.position.line == 3
    end

    test "a parenthesised vararg" do
      error = syntax_error("return function() return (...) end\n")

      assert error.message == @message
      assert error.position.line == 1
    end

    test "a vararg after a nested vararg function is still outside one" do
      error = syntax_error("local function f()\n  return function(...) return ... end, ...\nend\n")

      assert error.message == @message
      assert error.position.line == 2
    end

    test "the first offending vararg in source order is reported" do
      code = """
      local function f(a)
        return ..., function()
          return ...
        end
      end
      """

      assert syntax_error(code).position.line == 2
    end

    test "a vararg spread over several lines reports the line of the `...`" do
      error = syntax_error("local f = function()\n\n\n  print(1,\n    ...)\nend\n")

      assert error.position.line == 5
    end

    test "Lua.eval!/2 raises a CompilerException" do
      exception =
        assert_raise Lua.CompilerException, fn ->
          Lua.eval!(Lua.new(), "local function f() return select('#', ...) end\nreturn f()")
        end

      assert Exception.message(exception) =~ @message
      assert Lua.format_exception(exception) =~ ~r/line\s+1/
    end

    test "Lua.parse_chunk/1 returns the exception" do
      assert {:error, %Lua.CompilerException{} = exception} =
               Lua.parse_chunk("local function f() return ... end")

      assert Exception.message(exception) =~ @message
    end
  end

  describe "accepted" do
    test "the main chunk is a vararg function" do
      assert {:ok, _} = Parser.parse_structured("local x = ...\nreturn select('#', ...)")
    end

    test "a function whose parameter list ends in `...`" do
      code = """
      local function f(a, ...) return a, ... end
      local g = function(...) return {...} end
      local t = {}
      function t:m(...) return ... end
      function t.n(x, ...) return select('#', ...) end
      """

      assert {:ok, _} = Parser.parse_structured(code)
    end

    test "a vararg function inside a vararg function" do
      assert {:ok, _} =
               Parser.parse_structured("local function f(...)\n  return function(...) return ... end, ...\nend")
    end

    test "evaluates a vararg chunk" do
      assert {[3], _} = Lua.eval!(Lua.new(), "return select('#', ...) + 3")
    end
  end

  describe "load" do
    setup do
      %{lua: Lua.new(sandboxed: [])}
    end

    test "returns nil and the message for a non-vararg function using `...`", %{lua: lua} do
      code = """
      local f, err = load("local function f()\\n  return ...\\nend")
      return f, err
      """

      assert {[nil, message], _} = Lua.eval!(lua, code)
      assert message =~ @message
    end

    test "a loaded chunk is itself vararg", %{lua: lua} do
      assert {[2], _} = Lua.eval!(lua, ~S|return load("return select('#', ...)")(1, 2)|)
    end
  end
end
