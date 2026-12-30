defmodule Lua.Parser.CommentBoundaryTest do
  @moduledoc """
  A comment may go between any two tokens and changes nothing about the program.

  Every statement form below is written with its tokens separated by spaces.
  Each kind of comment is put into every gap, one gap at a time and then into
  all of them at once. The `:differential` test checks the same sources, and
  some invalid ones, against a reference `luac`; run it with
  `mix test --include differential`.
  """
  use ExUnit.Case, async: true

  alias Lua.Parser

  @luac System.find_executable("luac")

  @comments ["--[[c]]", "-- c\n", "--\n", "--[==[\n]==]", "--[[c]] -- c\n"]

  @valid [
    ";",
    "a = 1",
    "a , b . c , d [ 1 ] = 1 , 2",
    "local a",
    "local a , b = 1 , 2",
    "f ( )",
    "f ( 1 , 2 )",
    "f \"s\"",
    "f [[s]]",
    "f { }",
    "a . b : m ( )",
    "a : m \"s\"",
    "( f ) ( ) ( g ) . h = 1",
    "a [ 1 ] . b ( ) [ 2 ] : c { } . d = e",
    ":: l ::",
    "goto l ; :: l ::",
    "while x do break end",
    "do end",
    "do f ( ) end",
    "repeat f ( ) until x",
    "if a then end",
    "if a then b ( ) elseif c then d ( ) else e ( ) end",
    "for i = 1 , 10 do end",
    "for i = 1 , 10 , 2 do f ( i ) end",
    "for k , v in pairs ( t ) , u do end",
    "function f ( ) end",
    "function a . b . c : d ( x , ... ) return x , ... end",
    "function f ( ... ) end",
    "local function f ( a , b ) return end",
    "return",
    "return ;",
    "return 1 , 2",
    "return 1 ;",
    "x = - 1 ^ 2 .. not true and nil or # t ~= 3 // 4 % 5 & 6 | 7 ~ 8 << 1 >> 2",
    "x = ~ a < b <= c > d >= e == f + g - h * i / j",
    "x = { }",
    "x = { 1 , 2 ; k = 3 , [ 4 ] = 5 , }",
    "x = { f ( ) ; ... }",
    "x = function ( ) return function ( ... ) end end",
    "x = ( 1 )",
    "x = false",
    "f ( function ( ) end )"
  ]

  @invalid [
    "a",
    "a + 1",
    "f ( 1 , )",
    "a = 1 ,",
    "local",
    "local 1",
    "return 1 return 2",
    "( a ) = 1",
    "x = = 1",
    "if a end",
    "for i do end",
    "function ( ) end",
    "local a . b",
    "goto",
    ":: l",
    "break = 1",
    "x = { , }",
    "a : b",
    "f ( ) = 1",
    "end"
  ]

  test "a comment in any gap leaves the program as it was" do
    failures =
      for statement <- @valid,
          expected = tree(statement),
          source <- commented(statement),
          tree(source) != expected do
        source
      end

    assert failures == []
  end

  if @luac do
    @tag :differential
    @tag timeout: 600_000
    @tag :tmp_dir
    test "accepts and rejects commented statements as luac does", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "program.lua")

      failures =
        for statement <- @valid ++ @invalid,
            source <- commented(statement),
            File.write!(path, source),
            {_output, status} = System.cmd(@luac, ["-p", path], stderr_to_stdout: true),
            match?({:ok, _}, Lua.parse_chunk(source)) != (status == 0) do
          source
        end

      assert failures == []
    end
  end

  # One source for each comment in each gap, including before the first token
  # and after the last, and one with that comment in every gap.
  defp commented(statement) do
    tokens = String.split(statement, " ")

    for comment <- @comments,
        source <- [
          Enum.join([comment | Enum.intersperse(tokens, comment)] ++ [comment], " ")
          | for(gap <- 0..length(tokens), do: tokens |> List.insert_at(gap, comment) |> Enum.join(" "))
        ] do
      source
    end
  end

  # The syntax tree without positions and comments, or the parse error.
  defp tree(source) do
    case Parser.parse(source) do
      {:ok, chunk} -> strip(chunk)
      error -> error
    end
  end

  defp strip(%module{} = node), do: {module, node |> Map.from_struct() |> Map.delete(:meta) |> strip()}
  defp strip(map) when is_map(map), do: Map.new(map, fn {key, value} -> {key, strip(value)} end)
  defp strip(list) when is_list(list), do: Enum.map(list, &strip/1)
  defp strip(tuple) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> strip() |> List.to_tuple()
  defp strip(other), do: other
end
