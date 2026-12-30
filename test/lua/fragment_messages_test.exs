defmodule Lua.FragmentMessagesTest do
  use ExUnit.Case, async: true

  import Lua, only: [sigil_LUA: 2]

  defmodule NoEncoder do
    @moduledoc false
    defstruct [:a]
  end

  defp message(fun) do
    fun.()
    flunk("expected an exception")
  rescue
    error -> Exception.message(error)
  end

  # `source` is Elixir that holds a template, compiled as a file of its own.
  defp build_message(source) do
    message(fn -> Code.compile_string("import Lua\n" <> source, "template_case.ex") end)
  end

  test "the length of a table written as a hole says how to write it" do
    error = build_message(~S'~LUA"return #{1, 2}"')

    assert error =~ "# {...}"
    assert error =~ ~S"\#{"
  end

  test "an :args option that is not a list is the caller's mistake" do
    for script <- ["return ...", ~LUA"return ..."c] do
      assert_raise ArgumentError, "the :args option takes a list, got: 1", fn ->
        Lua.eval!(Lua.new(), script, args: 1)
      end

      assert_raise ArgumentError, fn -> Lua.eval(Lua.new(), script, args: 1) end
    end
  end

  test "an argument with no Lua form is named by position and kind" do
    lua = Lua.new()

    assert message(fn -> Lua.eval!(lua, "return ...", args: [1, self()]) end) =~
             "argument 2 of :args is a pid, which has no Lua form"

    assert message(fn -> Lua.eval!(lua, "return ...", args: [%{a: [make_ref()]}]) end) =~
             "argument 1 of :args holds a reference"

    assert message(fn -> Lua.eval!(lua, "return ...", args: [total: 5]) end) =~ "args: [%{...}]"
  end

  test "a struct with no encoder offers a way for a struct that is not yours" do
    error = message(fn -> ~LUA"return #{%NoEncoder{}}" end)

    assert error =~ "@derive"
    assert error =~ "defimpl Lua.Encoder, for: Lua.FragmentMessagesTest.NoEncoder"
  end

  test "a compiled program in a hole says what to use instead" do
    {:ok, program} = Lua.Fragment.compile(~LUA"return 1")

    assert message(fn -> ~LUA"return #{program}" end) =~ "Use the fragment it was made from"
  end

  test "a list that holds something else says which item" do
    lua = Lua.new()

    error = message(fn -> Lua.eval!(lua, [~LUA"local a = 1", "return a"]) end)
    assert error =~ "item 2 of the list"
    assert error =~ "Lua.Fragment.parse!/2"
  end

  test "two holes side by side are joined in Elixir" do
    assert build_message(~S|def_x = "a"; ~LUA"local #{def_x}#{def_x} = 1"|) =~ ~S"#{def_x <> def_x}"
  end

  test "a brace inside a comment in a hole" do
    error = build_message(~S|~LUA"return #{1 # the } rate}"|)

    assert error =~ "ends at a `}` inside its Elixir comment"
  end

  test "parsed text without a file is located by line and column" do
    error = message(fn -> Lua.Fragment.parse!("return (") end)

    refute error =~ "line:1"
    assert error =~ ~r/(^|\n)1:\d+: /
  end

  test "an error of a list with a break in it has a file and a line" do
    assert {:error, error, _lua} = Lua.eval(Lua.new(), [~LUA"break"])
    assert error.file == Path.relative_to_cwd(__ENV__.file)
    assert is_integer(error.line)
    assert Lua.format_exception(error) =~ Path.basename(__ENV__.file)
  end

  test "a name that is no Lua name after a dot offers an index" do
    assert message(fn -> ~LUA|local t = {} return t.#{"a b"}| end) =~ ~S"write t[#{key}]"
  end

  test "a parameter called vararg is asked for by its string" do
    error = message(fn -> ~LUA"return function(#{Lua.Fragment.splice([:vararg])}) end" end)

    assert error =~ ":..."
  end

  test "options keep the order of a keyword list" do
    fragment = Lua.Fragment.options([zeta: 1, alpha: 2, mid: nil], [])
    assert Lua.Fragment.to_source(~LUA"return #{fragment}") =~ ~r/zeta.*alpha/s
  end

  test "the formatted report of a parse error names the file" do
    {:error, error} = Lua.Fragment.parse("x = = 2", file: "rule 4")

    assert Exception.message(error) =~ "rule 4:1:5: "
    assert Lua.format_exception(error) =~ "rule 4:1:5"
  end

  test "text with more than one statement read as an expression says where the second starts" do
    assert {:error, error} = Lua.Fragment.parse("f() f()", as: :expression)
    assert {error.line, error.column} == {1, 5}
    assert Exception.message(error) =~ "1:5: expected one expression, got a statement"

    assert {:error, %{line: 2, column: 1}} = Lua.Fragment.parse("f()\nf()", as: :expression)
  end

  test "the excerpt of a long line shows only the part around the hole" do
    error = %Lua.Fragment.Error{
      reason: "no",
      line: 3,
      excerpt: {String.duplicate("a", 5000) <> "\#{x}" <> String.duplicate("b", 5000), 5001, 4}
    }

    [_, source, marks] = error |> Exception.message() |> String.split("\n") |> Enum.take(-3)

    assert String.length(source) < 200
    {start, _} = :binary.match(marks, "^^^^")
    assert String.slice(source, String.length(binary_part(marks, 0, start)), 4) == "\#{x}"
  end
end
