defmodule Lua.FragmentAdversarialPropertyTest do
  @moduledoc """
  Random programs, printed and read back, are the same program: the same tree,
  the same values and the same calls to the host in the same order.

  Programs are generated twice over: as source text with every literal form,
  stray parentheses, semicolons and comments, and as fragments composed the way
  an application would, from templates, values and text parsed at runtime.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Lua, only: [sigil_LUA: 2]

  alias Lua.AST.Expr
  alias Lua.Fragment
  alias Lua.Fragment.Error
  alias Lua.Parser

  @binops ~w(or and < > <= >= ~= == | ~ & << >> .. + - * / // % ^)
  @min_integer -0x8000_0000_0000_0000

  # Source text

  defp name, do: member_of(~w(a b c t f g probe _ a_1 v_1 _G self End ands))

  defp literal do
    member_of(
      ~w(nil true false 0 1 2 3. .5 1e2 1E-2 0x10 0XfF 0x.8p1 0xA.8P-1 0x1p4 0xffffffffffffffff 9223372036854775807) ++
        ~w(9223372036854775808 1e400 5e-324 0.1 100000000000000000000 0x7fffffffffffffff 3e0) ++
        [
          ~S|"q\"\\"|,
          ~S|'\n\r\t\0\0019\x41\z   z\u{20AC}'|,
          ~S|'\255\1950'|,
          "[[long ]=] \n]]",
          "[==[\n]] ]=] --[[ ]==]",
          "\"\\\n\"",
          ~S|"--"|,
          ~S|"]]"|,
          ~S|"é"|,
          ~s|"\#{x}"|
        ]
    )
  end

  # The parser takes comments between statements only, so `block_text/1` adds them.
  defp gap, do: frequency([{8, constant(" ")}, {1, constant("\n")}])

  defp seq(parts) do
    parts
    |> Enum.map_intersperse(gap(), fn
      text when is_binary(text) -> constant(text)
      generator -> generator
    end)
    |> fixed_list()
    |> map(&IO.iodata_to_binary/1)
  end

  defp comma(generator, opts), do: generator |> list_of(opts) |> map(&Enum.join(&1, ", "))

  defp expr_text(0), do: frequency([{2, literal()}, {3, name()}, {1, constant("...")}])

  defp expr_text(depth) do
    sub = expr_text(depth - 1)

    frequency([
      {3, expr_text(0)},
      {6, seq([sub, member_of(@binops), sub])},
      {4, seq([member_of(~w(- not # ~)), sub])},
      {3, seq(["(", sub, ")"])},
      {3, suffixed(depth)},
      {2, table_text(depth)},
      {1, seq(["function", params_text(), block_text(depth - 1), "end"])}
    ])
  end

  defp params_text, do: member_of(["()", "(...)", "(a)", "(a, b, ...)", "(self, ...)"])

  defp suffixed(depth) do
    sub = expr_text(depth - 1)

    bind(one_of([name(), seq(["(", sub, ")"])]), fn head ->
      suffix =
        one_of([
          seq([".", name()]),
          seq(["[", sub, "]"]),
          seq(["(", comma(sub, max_length: 2), ")"]),
          seq([":", name(), "(", comma(sub, max_length: 2), ")"]),
          member_of([~s| "s"|, " [[s]]", " {}", ":len()"])
        ])

      suffix |> list_of(max_length: 3) |> map(&IO.iodata_to_binary([head | &1]))
    end)
  end

  defp table_text(depth) do
    sub = expr_text(depth - 1)

    field =
      one_of([
        sub,
        seq([name(), "=", sub]),
        seq(["[", sub, "]", "=", sub]),
        member_of([~s|["end"] = 1|, ~s|["a b"] = 1|, ~s|["a"] = 1|])
      ])

    bind({list_of(field, max_length: 3), member_of([", ", "; "])}, fn {fields, separator} ->
      constant("{" <> Enum.join(fields, separator) <> "}")
    end)
  end

  defp call_text(depth) do
    sub = expr_text(max(depth - 1, 0))

    one_of([
      seq(["probe", "(", comma(sub, max_length: 3), ")"]),
      seq(["(probe)", "(", sub, ")"]),
      seq(["(", sub, ")", ":", "len", "()"]),
      seq(["(function(...)", "probe(...)", "return ...", "end)", "(", sub, ")"])
    ])
  end

  defp statement_text(0), do: call_text(0)

  defp statement_text(depth) do
    sub = expr_text(depth)
    body = block_text(depth - 1)

    frequency([
      {4, call_text(depth)},
      {3, seq(["local", name(), "=", sub])},
      {1, seq(["local", "a, b", "=", sub])},
      {1, seq(["local", name()])},
      {3,
       seq([member_of(["a", "t.x", "t[1]", "a, b", "(t).x", "(t)[2]"]), "=", comma(sub, min_length: 1, max_length: 2)])},
      {2, seq(["if", sub, "then", body, "end"])},
      {1, seq(["if", sub, "then", body, "elseif", sub, "then", body, "else", body, "end"])},
      {1, seq(["do", body, "end"])},
      {1, seq(["for i = 1, 2 do", body, "end"])},
      {1, seq(["for i = 2, 1, -1 do do", body, "end break", "end"])},
      {1, seq(["for k, v in pairs({1, 2}) do", body, "end"])},
      {1, seq(["repeat", body, "until true or", sub])},
      {1, seq(["while true do do", body, "end break", "end"])},
      {1, seq(["local function f", params_text(), body, "end"])},
      {1, seq(["function t.m", params_text(), body, "end"])},
      {1, seq(["function t:n", params_text(), body, "end"])}
    ])
  end

  defp block_text(depth) do
    statement = statement_text(depth)

    ending =
      one_of([constant(""), constant(""), constant("return"), seq(["return", comma(expr_text(depth), max_length: 2)])])

    bind({list_of({statement, member_of(["\n", ";", ";;", " -- t\n", "\n--[[l]]\n"])}, max_length: 3), ending}, fn
      {statements, ending} ->
        constant(IO.iodata_to_binary([Enum.map(statements, &Tuple.to_list/1), ending]))
    end)
  end

  # Trees

  # Everything but positions, comments and the spelling of a negative number.
  defp shape(%Expr.Number{value: value}) when value in [:nan], do: :nan
  defp shape(%Expr.Number{value: :neg_inf}), do: {:neg, {:number, :inf}}
  defp shape(%Expr.Number{value: @min_integer}), do: {:number, @min_integer}

  defp shape(%Expr.Number{value: value}) when is_number(value) do
    if value |> to_string() |> String.starts_with?("-"),
      do: {:neg, {:number, -value}},
      else: {:number, value}
  end

  defp shape(%Expr.Number{value: value}), do: {:number, value}
  defp shape(%Expr.UnOp{op: :neg, operand: operand}), do: {:neg, shape(operand)}

  defp shape(%module{} = node),
    do: {module, node |> Map.from_struct() |> Map.delete(:meta) |> Map.new(fn {k, v} -> {k, shape(v)} end)}

  defp shape(list) when is_list(list), do: Enum.map(list, &shape/1)
  defp shape(tuple) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> shape() |> List.to_tuple()
  defp shape(other), do: other

  # Running

  # What the program did: the host calls it made, in order, and how it ended.
  # Places in messages are dropped, since the text's lines are not the templates'.
  defp behaviour(script) do
    {:ok, calls} = Agent.start_link(fn -> [] end)

    lua =
      [max_instructions: 20_000]
      |> Lua.new()
      |> Lua.set!([:probe], fn args ->
        Agent.update(calls, &[Enum.map(args, fn a -> plain(a) end) | &1])
        args
      end)

    ending =
      case Lua.eval(lua, script, decode: false) do
        {:ok, values, _} -> {:ok, Enum.map(values, &plain/1)}
        {:error, %kind{} = error, _} -> {:error, kind, error |> Exception.message() |> without_places()}
      end

    {ending, Agent.get(calls, & &1)}
  end

  defp plain(value) when is_number(value) or is_binary(value) or is_atom(value), do: value
  defp plain(value) when is_tuple(value), do: elem(value, 0)
  defp plain(_), do: :other

  defp without_places(message), do: String.replace(message, ~r/ \(at [^)]*\)|\S+:\d+: |\n    written at [^\n]*/, "")

  property "a program read from text prints as the same program" do
    check all(source <- block_text(3), max_runs: 1_500) do
      with {:ok, chunk} <- Parser.parse(source),
           {:ok, %Fragment{kind: :block} = fragment} <- Fragment.parse(source, max_nesting_depth: :infinity),
           {:ok, program} <- Fragment.compile(fragment) do
        assert {:ok, printed} = Parser.parse(program.source), program.source
        assert shape(printed) === shape(chunk), source <> "\n---- printed as\n" <> program.source
        assert Fragment.to_source(Fragment.parse!(program.source)) == program.source

        behaviour = behaviour(source)
        assert behaviour(fragment) === behaviour, source
        assert behaviour(program) === behaviour, source <> "\n---- printed as\n" <> program.source
      else
        # `...` or a goto in the wrong place is refused by all three alike.
        _ -> :ok
      end
    end
  end

  property "an expression put in any hole is evaluated as one operand" do
    check all(
            text <- filter(expr_text(3), &(not String.starts_with?(&1, ["# ", "#\t"]))),
            op <- member_of(["+", "-", "*", "/", "^", "..", "==", "<", "and", "or"]),
            max_runs: 1_500
          ) do
      with {:ok, %Fragment{} = piece} <- Fragment.parse(text, max_nesting_depth: :infinity),
           {:ok, _} <- Parser.parse("local a, b = " <> text) do
        # The text of the same program, with the parentheses a person would write.
        pasted = &("local t, a, b, x = {}, 2, 3\n" <> String.replace(&1, "HOLE", "(" <> text <> "\n)"))

        cases = [
          {operand(op, piece), "x = HOLE #{op} a; return x"},
          {operand_right(op, piece), "x = a #{op} HOLE; return x"},
          {~LUA"""
           local t, a, b, x = {}, 2, 3
           x = -#{piece}
           return x
           """, "x = -HOLE; return x"},
          {~LUA"""
           local t, a, b, x = {}, 2, 3
           x = not #{piece}
           return x
           """, "x = not HOLE; return x"},
          {~LUA"""
           local t, a, b, x = {}, 2, 3
           x = #{piece}
           return x
           """, "x = HOLE; return x"},
          {~LUA"""
           local t, a, b, x = {}, 2, 3
           t[#{piece}] = 1
           return #{piece}, 1
           """, "t[HOLE] = 1; return HOLE, 1"},
          {~LUA"""
           local t, a, b, x = {}, 2, 3
           if #{piece} then probe(1) elseif #{piece} then probe(2) end
           """, "if HOLE then probe(1) elseif HOLE then probe(2) end"}
        ]

        for {fragment, source} <- cases do
          expected = behaviour(pasted.(source))

          assert behaviour(fragment) === expected,
                 "#{inspect(behaviour(fragment))} /= #{inspect(expected)}\n" <> source <> "\n" <> text

          assert behaviour(Fragment.compile!(fragment)) === expected, source <> "\n" <> text
        end
      else
        _ -> :ok
      end
    end
  end

  # One template for each operator, since an operator cannot be a hole.
  for op <- ["+", "-", "*", "/", "^", "..", "==", "<", "and", "or"] do
    left = "local t, a, b, x = {}, 2, 3\nx = \#{piece} #{op} a; return x"
    right = "local t, a, b, x = {}, 2, 3\nx = a #{op} \#{piece}; return x"
    sigil = fn text -> {:sigil_LUA, [delimiter: "\"\"\"", line: 1], [{:<<>>, [line: 1], [text]}, []]} end

    defp operand(unquote(op), piece), do: tap(unquote(Macro.prewalk(sigil.(left), & &1)), fn _ -> piece end)
    defp operand_right(unquote(op), piece), do: tap(unquote(sigil.(right)), fn _ -> piece end)
  end

  # Values

  defp scalar do
    one_of([
      integer(),
      member_of([@min_integer, @min_integer + 1, 0x7FFF_FFFF_FFFF_FFFF, -1, 0]),
      float(),
      member_of([-0.0, 5.0e-324, -5.0e-324, 1.7976931348623157e308, 1.0e15, 1.0e16, 0.1, :inf, :neg_inf]),
      boolean(),
      nil,
      binary(max_length: 12),
      member_of([
        "]]",
        "]==]",
        "--",
        "--[[",
        "\\",
        "\"",
        "\r\n",
        "\0" <> "7",
        <<0xFF, ?0>>,
        "end",
        "\u2028",
        "\#{x}",
        <<0xC3>>
      ]),
      member_of([:end, :atom, :"a b", :"]]"])
    ])
  end

  defp key do
    one_of([
      filter(integer(), &(&1 != 0)),
      binary(max_length: 6),
      member_of(["end", "a b", "a", "x\n", "", "1", "_ENV", "é", <<0xFF>>]),
      member_of([:ok, true, false]),
      member_of([0.5, -1.5, 1.0e100])
    ])
  end

  defp value, do: tree(scalar(), &one_of([list_of(&1, max_length: 4), map_of(key(), &1, max_length: 4)]))

  defp host_value(value) do
    lua = Lua.new()
    {encoded, lua} = Lua.encode!(lua, value)
    lua |> Lua.decode!(encoded) |> sorted()
  end

  # A table has no order.
  defp sorted(list) when is_list(list), do: list |> Enum.map(&sorted/1) |> Enum.sort()
  defp sorted({key, value}), do: {key, sorted(value)}
  defp sorted(other), do: other

  property "a value arrives as Lua.encode!/2 would have made it" do
    check all(value <- value(), max_runs: 1_000) do
      expected = host_value(value)

      fragment = ~LUA"""
      local t = {k = #{value}, [1] = #{value}}
      local function id(...) return ... end
      return #{value}, t.k, t[1], id(#{value}, 1), (function() return #{value} end)()
      """

      for script <- [fragment, Fragment.compile!(fragment)] do
        {[a, b, c, d, e], _} = Lua.eval!(script)
        for got <- [a, b, c, d, e], do: assert(sorted(got) === expected)
      end
    end
  end

  property "a value never changes how many statements a program has" do
    check all(value <- value(), max_runs: 500) do
      template = fn value ->
        ~LUA"""
        first = 1
        local x = #{value}
        probe(#{value}, {#{value}}, {[1] = #{value}})
        last = 2
        """
      end

      {:ok, printed} = value |> template.() |> Fragment.compile!() |> Map.fetch!(:source) |> Parser.parse()
      assert length(printed.block.stmts) == 4
    end
  end

  # Composition

  @pieces [
    "(probe)(1)",
    "('s'):len()",
    "local a = f",
    "a = b",
    "do local a_1 = 1; probe(a_1) end",
    "do return probe(9) end",
    "goto_ = 1",
    "::l1:: probe(2)",
    "do ::l2:: end",
    "for i = 1, 2 do if i == 1 then goto cont end probe(i) ::cont:: end",
    "-- only a comment",
    "probe(3) -- after\n-- before\nprobe(4)",
    "--[[ x ]] probe(5) --[==[ y ]] ]==]",
    "local v_1 = 1; v_1 = v_1 + 1; probe(v_1)",
    "return probe(6)",
    "return",
    "break",
    "repeat local x = probe(7) until x"
  ]

  defp piece do
    leaf = @pieces |> member_of() |> map(&Fragment.parse!/1)

    tree(leaf, fn inner ->
      one_of([
        inner |> list_of(max_length: 4) |> map(fn pieces -> ~LUA"#{pieces}" end),
        map(inner, fn piece -> ~LUA"do #{piece} end" end),
        # A label is any term. A small one will do: left to grow with the run
        # number, building them takes most of the time.
        map({inner, resize(term(), 5)}, fn {piece, label} -> Fragment.label(piece, label) end),
        map(inner, fn piece ->
          v = Fragment.fresh("v")

          ~LUA"""
          for _, #{v} in ipairs({10, 20}) do
            #{piece}
            probe(#{v})
          end
          """
        end),
        map(inner, fn piece ->
          v = Fragment.fresh("a")

          ~LUA"""
          local #{v} = 5
          #{piece}
          ;(probe)(#{v})
          """
        end),
        map(inner, fn piece ->
          ~LUA"""
          local function run()
            #{piece}
          end
          run()
          """
        end)
      ])
    end)
  end

  property "composed pieces behave alike from the tree and from the text" do
    check all(piece <- piece(), max_runs: 1_000) do
      case Fragment.compile(piece) do
        {:ok, program} ->
          assert behaviour(piece) === behaviour(program), program.source

          lines = program.source |> String.split("\n") |> length()
          for {line, origin} <- program.origins, do: assert(line in 1..lines and origin.line >= 1)

        {:error, %Error{reason: reason}} ->
          refute reason =~ "does not parse"
          assert {{:error, Lua.CompilerException, _}, []} = behaviour(piece)
      end
    end
  end

  property "a fresh variable is not changed by the piece it surrounds" do
    check all(names <- list_of(member_of(~w(v v_1 v_2 v_3 v_4)), max_length: 4)) do
      v = Fragment.fresh("v")
      hostile = Fragment.parse!(Enum.map_join(names, "\n", &"local #{&1} = 'x'; #{&1} = 'y'; _G['#{&1}'] = 'z'"))

      fragment = ~LUA"""
      local #{v} = 1
      #{hostile}
      return #{v}
      """

      assert {[1], _} = Lua.eval!(fragment)
      assert {[1], _} = Lua.eval!(Fragment.compile!(fragment))
    end
  end

  property "parse/2 gives an answer for any text" do
    word =
      member_of(
        ~w"local function return end do if then else for in while repeat until not and or a b t ... .. . , ; = == ( ) [ ] { } # ^ - :: : 1 0x 1e999 [[ ]] -- --[[ ]] ' \" \\ \n #!"
      )

    check all(
            text <- one_of([map(list_of(word, max_length: 30), &Enum.join(&1, " ")), string(:ascii), binary()]),
            max_runs: 3_000
          ) do
      assert match?({:ok, %Fragment{}}, Fragment.parse(text)) or
               match?({:error, %Lua.CompilerException{}}, Fragment.parse(text))
    end
  end
end
