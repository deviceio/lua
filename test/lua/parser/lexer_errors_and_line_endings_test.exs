defmodule Lua.Parser.LexerErrorsAndLineEndingsTest do
  @moduledoc """
  Pins the user-facing syntax errors the lexer raises for oversized decimal
  escapes and raw carriage returns in short strings, and the line numbers
  reported after each of the four line-break forms (LF, CR, CRLF, LFCR).

  Expected lines and messages were compared against `luac -p` (Lua 5.5, the
  only reference installed; its `llex.c` treats these inputs the same way as
  5.3).
  """
  use ExUnit.Case, async: true

  alias Lua.Parser

  defp error_line_and_message(code) do
    assert {:error, [error | _]} = Parser.parse_structured(code)
    {error.position.line, error.message}
  end

  describe "oversized decimal escapes" do
    # {source, luac line, luac message}
    @cases [
      {~S|return "\256"|, 1, ~S|decimal escape too large near '"\256"'|},
      {~S|return "\256x"|, 1, ~S|decimal escape too large near '"\256x'|},
      {~S|return "ab\999 cd"|, 1, ~S|decimal escape too large near '"ab\999 '|},
      {"\n\nreturn \"ab\\300\"", 3, ~S|decimal escape too large near '"ab\300"'|},
      {"local a\n\rreturn \"ab\\300\"", 2, ~S|decimal escape too large near '"ab\300"'|},
      {"local a\r\nreturn \"ab\\300\"", 2, ~S|decimal escape too large near '"ab\300"'|},
      {~S|return "a\x41\300"|, 1, ~S|decimal escape too large near '"aA\300"'|},
      {~S|return "\256|, 1, ~S|decimal escape too large near '"\256'|},
      {"return 'a\\\nb\\300'", 2, "decimal escape too large near ''a\nb\\300''"}
    ]

    test "report luac's message and line" do
      for {code, line, message} <- @cases do
        assert {^line, ^message} = error_line_and_message(code), inspect(code)
      end
    end

    test "Lua.eval! raises a compile error with the message" do
      lua = Lua.new()

      assert_raise Lua.CompilerException, ~r/decimal escape too large near '"\\256"'/, fn ->
        Lua.eval!(lua, ~S|return "\256"|)
      end
    end

    test "Lua.parse_chunk returns a compile error with the message" do
      assert {:error, %Lua.CompilerException{errors: [message]}} = Lua.parse_chunk(~S|return "\256"|)
      assert message =~ ~S|decimal escape too large near '"\256"'|
    end

    test "load returns nil and the message with the line" do
      lua = Lua.new(sandboxed: [])

      {[nil, message], _} = Lua.eval!(lua, ~S|return load('\n\nreturn "ab\\300"')|)
      assert message =~ "at line 3"
      assert message =~ ~S|decimal escape too large near '"ab\300"'|
    end

    # `luac` prints the offending bytes raw. These messages are Elixir strings,
    # so a byte that is not valid UTF-8 is written as a `\ddd` escape instead.
    test "escapes bytes that are not valid UTF-8 in the quoted text" do
      for {code, message} <- [
            {~S|return "\xC8\256"|, ~S|decimal escape too large near '"\200\256"'|},
            {"return \"\xC8\\256\"", ~S|decimal escape too large near '"\200\256"'|},
            {~S|return "\256é"|, ~S|decimal escape too large near '"\256\195'|},
            {~S|return "é\256"|, ~S|decimal escape too large near '"é\256"'|}
          ] do
        assert {1, ^message} = error_line_and_message(code), inspect(code)
        assert {:error, formatted} = Parser.parse(code)
        assert String.valid?(formatted)

        error = assert_raise Lua.CompilerException, fn -> Lua.eval!(Lua.new(), code) end
        assert String.valid?(Exception.message(error))
        assert String.valid?(Lua.format_exception(error))
      end
    end

    test "escapes within range still compile" do
      lua = Lua.new()
      assert {[<<255, ?6>>], _} = Lua.eval!(lua, ~S|return "\2556"|)
      assert {[<<0, ?1>>], _} = Lua.eval!(lua, ~S|return "\0001"|)
    end
  end

  describe "raw carriage return in a short string" do
    test "is rejected like a raw newline, on the line it appears" do
      assert {2, "Unclosed string literal"} = error_line_and_message("local a\nlocal s = 'a\rb'")
      assert {1, "Unclosed string literal"} = error_line_and_message("local s = \"a\rb\"")
    end
  end

  describe "line breaks count once, whichever form" do
    # Each source puts a syntax error on the third line (luac agrees).
    for {name, nl} <- [lf: "\n", cr: "\r", crlf: "\r\n", lfcr: "\n\r"] do
      test "in code (#{name})" do
        nl = unquote(nl)
        assert {3, _} = error_line_and_message("local a = 1#{nl}local b = 2#{nl}x = = 1")
      end

      test "after a single-line comment (#{name})" do
        nl = unquote(nl)
        assert {3, _} = error_line_and_message("-- a#{nl}-- b#{nl}x = = 1")
      end

      test "after \\z in a string (#{name})" do
        nl = unquote(nl)
        assert {3, _} = error_line_and_message("local s = 'a\\z#{nl}b'#{nl}x = = 1")
      end
    end

    test "consecutive breaks of the same character are separate lines" do
      assert {3, _} = error_line_and_message("local a = 1\r\rx = = 1")
      assert {3, _} = error_line_and_message("local a = 1\n\n\rx = = 1")
    end
  end
end
