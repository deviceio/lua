defmodule Lua.Parser.PrefixExpressionTest do
  @moduledoc """
  Pins Lua 5.3 §3.4.10: calls, indexing and method calls apply only to a
  prefix expression (`var | functioncall | '(' exp ')'`). A literal, table
  constructor, function expression or operator expression is not one, so a
  `(` on the next line starts a new statement instead of calling it.
  Results were checked against `luac -p` / `lua`.
  """
  use ExUnit.Case, async: true

  alias Lua.AST.Statement
  alias Lua.Parser

  defp stmt_count(code) do
    {:ok, %{block: %{stmts: stmts}}} = Parser.parse(code)
    length(stmts)
  end

  defp run(code) do
    {result, _} = Lua.eval!(Lua.new(), code)
    result
  end

  describe "a literal or constructor followed by a parenthesis" do
    for {name, init} <- [
          {"table constructor", "{}"},
          {"string", ~s("s")},
          {"number", "1"},
          {"nil", "nil"},
          {"boolean", "true"},
          {"function expression", "function() end"},
          {"arithmetic", "1 + 2"},
          {"unary minus", "- 1"},
          {"concatenation", ~s("a" .. "b")}
        ] do
      test "#{name} ends the statement" do
        code = "local t = #{unquote(init)}\n(print)(1)"
        assert stmt_count(code) == 2
      end
    end

    test "the table constructor case runs as two statements" do
      code = """
      local t = {}
      (function(a) t[a], a = 10, 20 end)(1)
      return t[1]
      """

      assert run(code) == [10]
    end

    test "a leading semicolon gives the same result" do
      assert stmt_count("local t = {};\n(print)(1)") == 2
    end

    test "a string literal before a parenthesised string is two statements" do
      assert stmt_count(~S[local t = "s"
("x"):rep(2)]) == 2
    end
  end

  describe "prefix expressions still take calls" do
    test "a variable followed by a parenthesis on the next line is a call" do
      assert {:ok, %{block: %{stmts: [%Statement.Local{values: [%Lua.AST.Expr.Call{}]}]}}} =
               Parser.parse("local t = x\n(print)(1)")
    end

    test "a parenthesised expression followed by a parenthesis is a call" do
      assert stmt_count("local t = (print)\n(print)(1)") == 1
    end

    test "a parenthesised literal can be called, indexed and method-called" do
      assert stmt_count(~s|local t = ("x"):rep(2)|) == 1
      assert stmt_count(~s|local t = (1)(2)|) == 1
      assert stmt_count(~s|local t = ({})[1]|) == 1
    end

    test "a call result continues with further suffixes" do
      assert stmt_count("local t = f(1)(2).x:m(3)[4]") == 1
    end

    test "an operand of a binary operator takes its own call" do
      assert stmt_count("local t = 1 + f(2)") == 1
    end
  end

  describe "a literal followed by a suffix is a syntax error" do
    for code <- [
          "local t = {}{}",
          ~s|local t = "s"(print)|,
          ~s|local t = {}("x")|,
          ~s|local t = 1 .. 2 (3)|,
          ~s|local t = "s".x|,
          ~s|local t = {}:m()|,
          "local t = {}\n{}(print)"
        ] do
      test "rejects #{inspect(code)}" do
        assert {:error, _} = Parser.parse(unquote(code))
      end
    end

    test "reports the line PUC-Lua reports" do
      assert {:error, msg} = Parser.parse("local t = {}\n{}(print)")
      assert msg =~ "line 2"
    end
  end
end
