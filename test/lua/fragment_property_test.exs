defmodule Lua.FragmentPropertyTest do
  @moduledoc """
  A value put in a hole is data. Whatever it holds, it reaches Lua unchanged and
  none of it runs, whether the program is compiled from the tree or printed to
  text first.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Lua, only: [sigil_LUA: 2]

  alias Lua.Fragment
  alias Lua.Fragment.Error

  # Pieces that would end a string, a comment or a block if text were pasted.
  @hostile [
    ~s|"|,
    "'",
    "\\",
    "\n",
    "\r",
    "\r\n",
    <<0>>,
    "]]",
    "]=]",
    "[[",
    "--",
    "--[[",
    "\#{",
    "}",
    "end",
    " pwned() ",
    "\\z",
    "\\u{41}",
    "9",
    ";",
    <<255>>,
    <<0xC3>>,
    "é"
  ]

  defp hostile_string do
    [member_of(@hostile), binary(max_length: 4)]
    |> one_of()
    |> list_of(max_length: 8)
    |> map(&IO.iodata_to_binary/1)
  end

  # `pwned` must never be called. `seen` collects what Lua was given.
  defp lua do
    Lua.new()
    |> Lua.set!([:pwned], fn _ -> raise "a value was run as code" end)
    |> Lua.set!([:probe], fn args ->
      send(self(), {:seen, args})
      []
    end)
  end

  defp both_ways(fragment) do
    program = Fragment.compile!(fragment)

    for script <- [fragment, program] do
      {values, _} = Lua.eval!(lua(), script)
      values
    end
  end

  property "a string is the same string in every value position" do
    check all(string <- hostile_string()) do
      fragment = ~LUA"""
      -- every position a value can take
      local t = {#{string}, field_name = #{string}, [#{string}] = 1}
      local u = {#{string} = 2}
      assert(t[#{string}] == 1 and u[#{string}] == 2)
      return t[1], t.field_name, #{string}, (#{string}):len()
      """

      expected = [string, string, string, byte_size(string)]
      assert [^expected, ^expected] = both_ways(fragment)
    end
  end

  property "strings stay strings through spliced lists, options and nested fragments" do
    check all(strings <- list_of(hostile_string(), max_length: 4)) do
      inner = ~LUA[probe(#{Fragment.splice(strings)})]

      outer = ~LUA"""
      do
        #{inner}
      end
      """

      both_ways(outer)

      for _ <- 1..2 do
        assert_received {:seen, ^strings}
      end

      fields = Map.new(strings, &{&1, &1})
      options = Fragment.options(fields)

      if strings != [] do
        for [table] <- both_ways(~LUA[return #{options}]) do
          assert Map.new(table) == fields
        end
      end
    end
  end

  property "a name position takes a Lua name or nothing" do
    check all(string <- one_of([hostile_string(), string(:ascii, max_length: 8)])) do
      template = fn -> ~LUA[local #{string} = 1; local t = {}; t.#{string} = 2; return #{string}] end

      cond do
        # The template writes `t` itself, which a value may not take over.
        string == "t" ->
          assert_raise Error, template

        Lua.Lexer.name?(string) ->
          fragment = template.()
          assert [_, _] = both_ways(fragment)
          assert [[1], [1]] = both_ways(~LUA[local #{string} = 1; return #{Fragment.var(string)}])

        true ->
          assert_raise Error, template
          assert_raise ArgumentError, fn -> Fragment.var(string) end
      end
    end
  end

  property "text parsed at runtime is one piece of Lua or an error" do
    check all(string <- hostile_string()) do
      case Fragment.parse(string) do
        {:ok, %Fragment{}} -> :ok
        {:error, %Lua.CompilerException{}} -> :ok
      end
    end
  end

  property "numbers, booleans and nested tables arrive as they were" do
    scalar = one_of([integer(), float(), boolean(), hostile_string()])

    check all(value <- one_of([scalar, list_of(scalar, min_length: 1, max_length: 4)])) do
      expected = if is_list(value), do: Enum.with_index(value, fn v, i -> {i + 1, v} end), else: value

      for [result] <- both_ways(~LUA[return #{value}]) do
        assert result === expected
      end
    end
  end

  test "the edges of the number range" do
    values = [-9_223_372_036_854_775_808, 9_223_372_036_854_775_807, -0.0, :inf, :neg_inf]

    for value <- values, [result] <- both_ways(~LUA[return #{value}]) do
      assert result === value
    end
  end

  test "runtime text which nests too deeply is refused" do
    text = String.duplicate("(", 300) <> "1" <> String.duplicate(")", 300)
    assert {:error, %{errors: ["line:1:201: too many C levels" <> _]}} = Fragment.parse(text)
    assert {:ok, _} = Fragment.parse(text, max_nesting_depth: :infinity)
  end

  test "a hand-built tree with a bad name is refused" do
    bad = %Fragment{kind: :expr, ast: %Lua.AST.Expr.Var{name: "x; pwned()"}}
    assert {:error, %{reason: reason}} = Fragment.compile(~LUA[return #{bad}])
    assert reason =~ "is not a Lua name"
    assert_raise Error, fn -> Lua.eval!(lua(), ~LUA[return #{bad}]) end
  end

  test "eval/3 takes fragments and programs, and returns what stops them" do
    script = ~LUA[return #{"a"}]

    assert {:ok, ["a"], _} = Lua.eval(Lua.new(), script)
    assert {:ok, ["a"], _} = Lua.eval(Lua.new(), Fragment.compile!(script))

    value = "boom"
    assert {:error, %Lua.RuntimeException{}, _} = Lua.eval(Lua.new(), ~LUA[error(#{value})])

    assert {:error, %Lua.CompilerException{}, _} = Lua.eval(Lua.new(), Fragment.var("x"))
  end

  test "a hole may span several lines" do
    script = ~LUA"""
    local a = #{Enum.join(
      ["x", "y"],
      "-"
    )}
    local t = {#{String.to_atom("k")} =
      #{
        1
      }}
    return a, t.k
    """

    assert {["x-y", 1], _} = Lua.eval!(script)
  end

  test "origins follow the program's lines around a function in an until condition" do
    text = "repeat\n  local x = 1\nuntil (function()\n  return true\nend)()"
    program = text |> Fragment.parse!(file: "loop.lua") |> Fragment.compile!()
    body = Enum.find_index(String.split(program.source, "\n"), &(&1 =~ "local x")) + 1

    assert %{file: "loop.lua", line: 2} = Lua.Program.origin(program, body)
  end
end
