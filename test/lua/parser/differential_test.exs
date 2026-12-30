defmodule Lua.Parser.DifferentialTest do
  @moduledoc """
  Generates sources near the edges of the grammar: valid programs with tokens
  inserted, deleted, duplicated, replaced or swapped, and comments between them.

  Whatever the input, the parser must answer with a result or its own error.
  The `:differential` property also checks that it accepts exactly what a
  reference `luac` accepts. Forms that only exist in Lua 5.4 and later are left
  out of the generator, so any installed version can act as the reference. Run it
  with `mix test --include differential`.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  @luac System.find_executable("luac")

  @programs [
    "local a , b = 1 , 2",
    "a . b [ 1 ] , c = f ( x , y ) , { 1 , 2 ; k = 3 , [ 4 ] = 5 , }",
    "if a then b ( ) elseif c then d ( ) else e ( ) end",
    "while x < 10 do x = x + 1 ; break end",
    "repeat local y until y",
    "for i = 1 , 10 , 2 do f ( i ) end",
    "for k , v in pairs ( t ) do end",
    "function a . b . c : d ( x , ... ) return x , ... end",
    "local function f ( a , b ) return end",
    "do local z end return 1 , 2 ;",
    "goto l ; :: l :: ; x ( )",
    "a : m \"s\" ; b : n { } ; c { 1 } ; d 'x'",
    "x = - 1 ^ 2 .. not true and nil or # t ~= 3 // 4 % 5 & 6 | 7 ~ 8 << 1 >> 2",
    "x = function ( ) return function ( ... ) end end",
    "( f ) ( ) ( g ) . h = 1",
    "a = b [ c ] . d : e ( ) ( ) . f"
  ]

  @words ~W|a 1 , ; . : :: = + - .. ... # ^ ~ < ( ) { } [ ] and break do else elseif end for function goto if in
            local nil not or repeat return then until while 1..2 1e 0x 3and 1.2.3 "s" "\q" "\x4" "\u{}" [[z]] [=x
            --[[c @ $ \\|

  @comments ["--[[c]]", "-- c\n", "--[==[\n]==]"]

  property "never raises, whatever bytes it is given" do
    check all(source <- one_of([binary(), token_soup(), mutated_program()]), max_runs: 1000) do
      case Lua.parse_chunk(source) do
        {:ok, _chunk} -> :ok
        {:error, error} -> assert String.valid?(Exception.message(error))
      end
    end
  end

  if @luac do
    @tag :differential
    @tag timeout: 600_000
    property "accepts exactly what luac accepts" do
      path = Path.join(System.tmp_dir!(), "parser_differential_#{System.unique_integer([:positive])}.lua")
      on_exit(fn -> File.rm(path) end)

      check all(program <- mutated_program(), max_runs: 2000) do
        # A file that starts with `#` has that line skipped by `luac`.
        source = "\n" <> program
        File.write!(path, source)
        {output, status} = System.cmd(@luac, ["-p", path], stderr_to_stdout: true)

        if not newer_than_reference?(source, output) do
          assert match?({:ok, _}, Lua.parse_chunk(source)) == (status == 0),
                 "luac #{if status == 0, do: "accepts", else: "rejects"} #{inspect(source)}\n#{output}"
        end
      end
    end
  end

  # Where Lua 5.4 and 5.5 differ from 5.3 on sources this generator can build:
  # a named `...` parameter, and loop variables that cannot be assigned.
  defp newer_than_reference?(source, output) do
    source =~ ~r/function[^)]*\.\.\.\s*(--\[=*\[\s*c?\]=*\]\s*|-- c\n\s*)*[a-z]/ or output =~ "const variable"
  end

  defp token_soup do
    gen all(tokens <- list_of(member_of(@words ++ @comments ++ ["\n", "\"", "'", <<0xFF>>]), max_length: 25)) do
      Enum.join(tokens, " ")
    end
  end

  defp mutated_program do
    gen all(
          program <- member_of(@programs),
          edits <- list_of(edit(), max_length: 3),
          separator <- member_of([" ", "\n", " --[[c]] ", " -- c\n"])
        ) do
      edits
      |> Enum.reduce(String.split(program, " "), &apply_edit/2)
      |> Enum.join(separator)
    end
  end

  defp edit do
    one_of([
      {constant(:insert), non_negative_integer(), member_of(@words ++ @comments)},
      {constant(:replace), non_negative_integer(), member_of(@words)},
      {member_of([:delete, :duplicate, :swap]), non_negative_integer(), constant(nil)}
    ])
  end

  defp apply_edit(_edit, []), do: []

  defp apply_edit({kind, position, word}, tokens) do
    index = rem(position * 7, length(tokens))

    case kind do
      :insert -> List.insert_at(tokens, index, word)
      :replace -> List.replace_at(tokens, index, word)
      :delete -> List.delete_at(tokens, index)
      :duplicate -> List.insert_at(tokens, index, Enum.at(tokens, index))
      :swap -> swap(tokens, index)
    end
  end

  defp swap(tokens, index) do
    case Enum.split(tokens, index) do
      {before, [a, b | rest]} -> before ++ [b, a | rest]
      _ -> tokens
    end
  end
end
