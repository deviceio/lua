defmodule Website.BytecodeListingTest do
  @moduledoc """
  The bytecode listing shows nested blocks of instructions as rows, never as the
  compiler's own terms.
  """

  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias DemoWeb.Bytecode
  alias Website.GcExamples
  alias Website.LuaSandbox

  @site_sources for example <-
                      LuaSandbox.home_snippets() ++
                        LuaSandbox.examples() ++
                        LuaSandbox.tour_lessons() ++
                        GcExamples.all(),
                    source = example[:source],
                    do: {example[:id] || example[:slug], source}

  # One program per instruction that holds a block, and per instruction whose
  # operands are not plain registers, with the instruction each one must list.
  @programs [
    {:test, "local a = ... if a then a = 1 elseif a == nil then a = 2 else a = 3 end"},
    {:test_and, "local a, b = ... return a and b"},
    {:test_or, "local a, b = ... return a or (b and 2)"},
    {:while_loop, "local n = 0 while n < 3 do if n == 1 then break end n = n + 1 end"},
    {:repeat_loop, "local n = 0 repeat n = n + 1 until n > 3"},
    {:numeric_for, "for i = 1, 3 do for j = i, 3 do print(j) end end"},
    {:generic_for, "for k, v in pairs({}) do local f = function() return k, v end end"},
    {:closure, "local x = 1 local function f() while x do x = nil end end f()"},
    {:call_self,
     "local function fib(n) if n < 2 then return n end return fib(n - 1) + fib(n - 2) end return fib(5)"},
    {:goto, "local n = 0 ::top:: n = n + 1 if n < 3 then goto top end"},
    {:close_upvalues, "for i = 1, 2 do local f = function() return i end end"},
    {:set_list, "local function f() return 1, 2 end return {f()}"},
    {:not_equal, "local a, b = ... return a ~= b, a > b, a >= b"},
    {:return_vararg, "return ..."},
    {:add, "local a, b = ... return a + b, a - b, a * b, a / b, a // b, a % b, a ^ b"},
    {:bitwise_and, "local a, b = ... return a & b, a | b, a ~ b, a << b, a >> b, -a, ~a"}
  ]

  defp blocks(source) do
    case LuaSandbox.compile(source) do
      {:ok, _chunk, blocks} -> blocks
      {:error, _} -> []
    end
  end

  defp assert_readable(source) do
    blocks = blocks(source)

    for {block, selected} <- Enum.with_index(blocks) do
      for row <- block.instructions do
        operands = Bytecode.format_args(row.op, row.args)

        refute operands =~ ~r/\{:|\[\{|…|=-|multi\(/,
               "#{row.op} is listed as #{operands} in:\n#{source}"
      end

      html =
        render_component(&DemoWeb.BytecodeComponents.bytecode_panel/1,
          blocks: blocks,
          selected: selected
        )

      refute html =~ ~r/\{:|\[\{/, "raw terms in the listing of:\n#{source}"
    end

    blocks
  end

  test "every script on the site is listed readably" do
    listed =
      for {name, source} <- @site_sources, reduce: 0 do
        count ->
          assert is_binary(name)
          count + length(assert_readable(source))
      end

    assert listed > length(@site_sources) / 2
  end

  for {op, source} <- @programs do
    test "#{op} is listed readably" do
      blocks = assert_readable(unquote(source))

      assert Enum.any?(blocks, fn block ->
               Enum.any?(block.instructions, &(&1.op == unquote(op)))
             end)
    end
  end

  # The compiler marks "as many values as there turn out to be" with negative
  # numbers and tuples. Each listing says which it is.
  @counts [
    {"local f = ... return f()", :call, "args=0, results=returned to caller"},
    {"local f = ... print(f())", :call, "args=0, results=all"},
    {"local f = ... print(f())", :call, "args=all, results=0"},
    {"local f = ... print(1, f())", :call, "args=1 + all, results=0"},
    {"print(...)", :call, "args=..., results=0"},
    {"print(1, 2, ...)", :call, "args=2 + ..., results=0"},
    {"local o = ... o:m(...)", :call, "args=1 + ..., results=0"},
    {"print(...)", :vararg, "count=all"},
    {"local a = ... return a", :vararg, "count=1"},
    {"return 1, ...", :return, "count=1 + ..."},
    {"local f = ... return 1, f()", :return, "count=1 + all"},
    {"local f = ... return {1, f()}", :set_list, "count=1 + all"},
    {"return {...}", :set_list, "count=all"}
  ]

  for {source, op, expected} <- @counts do
    test "#{op} in `#{source}` shows #{expected}" do
      listed =
        for block <- blocks(unquote(source)),
            row <- block.instructions,
            row.op == unquote(op),
            do: Bytecode.format_args(row.op, row.args)

      assert Enum.any?(listed, &(&1 =~ unquote(expected))), "listed as #{inspect(listed)}"
    end
  end

  test "a loop's blocks follow it as numbered, indented rows" do
    [block] = blocks("local n = 0\nwhile true do\n  n = n + 1\nend\nreturn n\n")

    assert Enum.map(block.instructions, & &1.pc) ==
             Enum.to_list(0..(length(block.instructions) - 1))

    loop = Enum.find_index(block.instructions, &(&1.op == :while_loop))

    assert [
             %{op: :while_loop, depth: 0, line: 2},
             %{op: :load_boolean, depth: 1, line: 2, section: "condition"},
             %{op: :source_line, depth: 1, line: 3, section: "body"},
             %{op: :add_k, depth: 1, line: 3, section: nil},
             %{op: :move, depth: 1, line: 3},
             %{op: :source_line, depth: 0, line: 5} | _
           ] = Enum.drop(block.instructions, loop)
  end

  test "rows after a block keep the line of the instruction that holds it" do
    [block] = blocks("local t = false\nlocal x = t and (\n  t or 1)\nreturn x\n")
    lines = for row <- block.instructions, row.depth == 0, do: row.line
    assert lines == Enum.sort_by(lines, &(&1 || 0))
  end

  test "an until condition is on the last line of the loop body" do
    [block] = blocks("local n = 0\nrepeat\n  n = n + 1\nuntil n > 3\n")

    assert %{depth: 1, line: line} = Enum.find(block.instructions, &(&1.section == "until"))
    assert line in [3, 4]
  end

  test "nested rows count toward the listing limit" do
    source = "while true do " <> String.duplicate("x = 1 ", 600) <> "end"

    assert [%{instructions: rows, omitted: omitted}] = blocks(source)
    assert length(rows) == 500
    assert omitted > 0
  end
end
