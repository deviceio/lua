defmodule Lua.Parser.StrictGrammarTest do
  @moduledoc """
  Pins forms near the edges of the Lua 5.3 grammar (§3 and §9): what must be
  rejected, what the message says, and where comments may go.
  """
  use ExUnit.Case, async: true

  alias Lua.Parser

  defp message(source) do
    assert {:error, message} = Parser.parse(source)
    String.replace(message, ~r/\e\[[0-9;]*m/, "")
  end

  defp assert_error(source, text, line, column) do
    message = message(source)
    assert message =~ text
    assert message =~ "line #{line}, column #{column}"
  end

  describe "return ends its block" do
    test "rejects a statement after return" do
      assert_error("return 1 return 2", "Expected the block to end after 'return', got 'return'", 1, 10)
      assert_error("return\n;\nx = 1", "Expected the block to end after 'return', got 'x'", 3, 1)
      assert_error("return 1;;", "got ';'", 1, 10)
      assert_error("do return;; end", "got ';'", 1, 11)
    end

    test "accepts one semicolon and comments after return" do
      for source <- [
            "return",
            "return;",
            "return 1;",
            "return; -- done",
            "return 1 --[[a]] ; --[[b]]",
            "do return --[[a]] end",
            "if x then return 1; else return 2 end"
          ] do
        assert {:ok, _} = Parser.parse(source), source
      end
    end
  end

  describe "trailing and missing commas" do
    test "rejects a trailing comma in argument and expression lists" do
      assert_error("f(1,)", "Expected expression after ',', got ')'", 1, 5)
      assert_error("a:b(1,)", "Expected expression after ',', got ')'", 1, 7)
      assert_error("x = 1,", "Expected expression after ','", 1, 7)
      assert_error("local x = 1,\ny = 2", "Expected expression", 2, 3)
      assert_error("return 1,", "Expected expression after ','", 1, 10)
      assert_error("for k in next, do end", "Expected expression after ',', got 'do'", 1, 16)
    end

    test "rejects a trailing comma in a parameter list" do
      assert_error("function f(a,) end", "Expected parameter name or '...' after ',', got ')'", 1, 14)
      assert_error("f = function(a, b,) end", "Expected parameter name or '...' after ','", 1, 19)
    end

    test "points at the opener when the input ends inside a list" do
      assert_error("f(1,", "Unclosed", 1, 2)
    end

    test "keeps the separators table constructors allow" do
      assert {:ok, _} = Parser.parse("t = {1, 2,}")
      assert {:ok, _} = Parser.parse("t = {a = 1; [2] = 3;}")
    end
  end

  describe "assignment targets" do
    test "rejects a parenthesised name, field or index" do
      for source <- ["(a) = 1", "(a.b) = 1", "(a[1]) = 1", "((a)) = 1", "a, (b) = 1, 2"] do
        assert message(source) =~ "Cannot assign to a parenthesised expression", source
      end
    end

    test "accepts a target that only begins with parentheses" do
      for source <- ["(a).b = 1", "(a)[1] = 2", "(f()).x, (g)[1] = 1, 2"] do
        assert {:ok, _} = Parser.parse(source), source
      end
    end
  end

  describe "comments between tokens" do
    @program ~w|local t = { 1 , x = 2 , [ 3 ] = 4 } ; local function f ( a , ... ) return a , ... end
                t . x , t [ 1 ] = f ( t : m "s" ) , - 1 + 2 ^ 3 .. "a" ; for i = 1 , 2 , 1 do break end
                for k , v in pairs ( t ) do end while not x do end repeat until true
                if a then elseif b then else end goto l ; :: l :: function a . b : c ( ) return ; end|

    test "may go between any two tokens" do
      for comment <- ["--[[c]]", "-- c\n", "--[==[\n]==]"], index <- 0..length(@program) do
        source = @program |> List.insert_at(index, comment) |> Enum.join(" ")

        assert {:ok, _} = Parser.parse(source), source
      end
    end

    test "do not change what the program compiles to" do
      plain = "local a = 1 local b = a return f ( a ) . x [ b ] : m { } , - a + b"

      commented = plain |> String.split(" ") |> Enum.join(" --[[c]] ")

      assert {:ok, expected} = Lua.Compiler.compile(elem(Parser.parse(plain), 1))
      assert {:ok, actual} = Lua.Compiler.compile(elem(Parser.parse(commented), 1))
      assert actual == expected
    end

    test "do not end an expression" do
      lua = Lua.new()

      assert {[2], _} = Lua.eval!(lua, "local x = 1 -- one\n + 1\nreturn x")
      assert {[3], _} = Lua.eval!(lua, "local function f(a) return a end\nreturn f -- call\n(3)")
    end
  end

  describe "a first line starting with #" do
    test "is skipped without moving the lines after it" do
      assert_error("#!/usr/bin/env lua\nx = = 1", "Expected expression", 2, 5)
      assert_error("#!/usr/bin/env lua\r\nx = \"\\q\"", ~S|Invalid escape sequence '\q'|, 2, 6)
    end
  end

  describe "numerals and escapes" do
    test "rejects a number that runs into a hex digit or a dot" do
      for source <- ["x = 1..2", "x = 5..\"\"", "x = 3and 4", "x = 1.2.3", "x = 0x1.8p1.5", "x = 1e5e"] do
        assert message(source) =~ "Malformed number near", source
      end

      assert_error("x = 1..2", "Malformed number near '1..2'", 1, 5)
      assert_error("x = 1e", "Malformed number near '1e'", 1, 5)
      assert_error("x = 0x", "Malformed number near '0x'", 1, 5)
    end

    test "rejects an escape sequence Lua 5.3 does not have" do
      assert_error(~S|x = "a\qb"|, ~S|Invalid escape sequence '\q' in string|, 1, 7)
      assert_error(~S|x = "\xZZ"|, ~S|Invalid escape sequence '\xZZ'|, 1, 6)
      assert_error(~S|x = "\u{110000}"|, ~S|Invalid escape sequence '\u{110000}'|, 1, 6)
      assert_error(~S|x = "\u{}"|, ~S|Invalid escape sequence '\u{}'|, 1, 6)
      assert message("x = \"\\\xFF\"") =~ ~S|Invalid escape sequence '\\255'|
    end
  end
end
