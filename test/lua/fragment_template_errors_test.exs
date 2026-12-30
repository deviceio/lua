defmodule Lua.FragmentTemplateErrorsTest do
  @moduledoc "What a mistake in a `~LUA` sigil says, and where it points."
  use ExUnit.Case, async: true

  # Compiles `body` as it would stand on line 2 of `lib/broken.ex`.
  defp mistake(body, exception \\ Lua.CompilerException) do
    assert_raise exception, fn ->
      ("import Lua\n" <> body)
      |> Code.string_to_quoted!(file: "lib/broken.ex", columns: true)
      |> Code.eval_quoted([], file: "lib/broken.ex")
    end
  end

  test "names the file, line and column, and shows the line as written" do
    error = mistake(~S|fn x -> ~LUA[if #{x} the return 1 end] end|)

    assert %{file: "lib/broken.ex", line: 2, column: 22} = error

    assert Exception.message(error) == """
           Failed to compile Lua!

           lib/broken.ex:2:22: expected 'then', got 'the'

              2 │ if \#{x} the return 1 end
                          ^
           """
  end

  test "in a heredoc, the line is the line in the file" do
    error =
      mistake(~S'''
      fn x ->
        ~LUA"""
        local a = #{x}
        local b = a )
        """
      end
      ''')

    assert %{line: 5, column: 15} = error
    assert Exception.message(error) =~ "lib/broken.ex:5:15: expected an expression"
    assert Exception.message(error) =~ "local b = a )"
  end

  test "an escaped hole earlier on the line does not move the column" do
    error = mistake(~S|fn x -> ~LUA"return \#{t} + #{x} +" end|)

    assert error.column == String.length(~S|fn x -> ~LUA"return \#{t} + #{x} +|) + 1
  end

  test "a mistake without holes reads the same way" do
    assert Exception.message(mistake(~S|~LUA[return )]|)) =~ "lib/broken.ex:2:13: expected an expression"
  end

  for {name, body, message} <- [
        {"an operator", ~S|fn x, op -> ~LUA[return #{x} #{op} 2] end|,
         "a hole cannot stand for an operator. Write one template for each operator you allow"},
        {"a string", ~S|fn x -> ~LUA[return 'a #{x}'] end|,
         ~S|a hole cannot be inside a Lua string. Close the string and join: "text " .. #{x}|},
        {"a long string", ~S|fn x -> ~LUA"return [[a #{x}]]" end|, "a hole cannot be inside a Lua string"},
        {"part of a name", ~S|fn x -> ~LUA[return foo_#{x}] end|,
         ~S|a hole cannot be part of a name. Build the whole name in Elixir: #{"foo_#{x}"}|},
        {"a comment", ~S|fn x -> ~LUA[return 1 -- step #{x}] end|,
         "a hole cannot be inside a comment. Use Lua.Fragment.label/2 to name a piece"},
        {"a brace that never closes", ~S|fn x -> ~LUA"return #{x" end|,
         ~S|#{ does not close around an Elixir expression. Write \#{ for the text itself|}
      ] do
    test "a hole in #{name}" do
      message = unquote(message)
      assert Exception.message(mistake(unquote(body))) =~ message
    end
  end

  test "bad Elixir in a hole is reported by Elixir, at its column" do
    error = mistake(~S|fn x -> ~LUA"return #{x + }" end|, TokenMissingError)

    assert error.file =~ "lib/broken.ex"
    assert error.line == 2
  end

  test "no message names a token type or shows a placeholder" do
    for body <- [
          ~S|fn x -> ~LUA[for #{x} do end] end|,
          ~S|fn x -> ~LUA[return f(#{x} #{x})] end|,
          ~S|fn x -> ~LUA[local t = { #{x} ] end|,
          ~S|fn x -> ~LUA[while #{x} end] end|,
          ~S|fn x -> ~LUA[function #{x}.() end] end|
        ] do
      message = Exception.message(mistake(body))
      refute message =~ ~r/:(keyword|delimiter|operator|identifier|eof)\b/
      refute message =~ "___"
    end
  end
end
