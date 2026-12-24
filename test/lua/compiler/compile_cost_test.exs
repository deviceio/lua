defmodule Lua.Compiler.CompileCostTest do
  use ExUnit.Case, async: true

  # Reductions, not time, so a busy machine does not change the answer.
  defp cost(source) do
    fn ->
      {:reductions, before} = Process.info(self(), :reductions)
      {:ok, ast} = Lua.Parser.parse(source)
      {:ok, _proto} = Lua.Compiler.compile(ast)
      {:reductions, later} = Process.info(self(), :reductions)
      exit({:cost, later - before})
    end
    |> spawn_monitor()
    |> then(fn {pid, ref} ->
      assert_receive {:DOWN, ^ref, :process, ^pid, {:cost, cost}}, 60_000
      cost
    end)
  end

  defp repeat(n, fun), do: Enum.map_join(1..n, fun)

  # Each shape once cost the square of its size to compile.
  shapes = [
    table_constructors: quote(do: fn n -> "return " <> String.duplicate("{", n) <> String.duplicate("}", n) end),
    do_blocks: quote(do: fn n -> String.duplicate("do ", n) <> String.duplicate("end ", n) end),
    return_list: quote(do: fn n -> "local x return x" <> String.duplicate(", x", n) end),
    assignment_list: quote(do: fn n -> "a" <> String.duplicate(", a", n) <> " = 1" end),
    index_chain: quote(do: fn n -> "local a return a" <> String.duplicate(".b", n) end),
    call_chain: quote(do: fn n -> "local a a" <> String.duplicate("()", n) end),
    negations: quote(do: fn n -> "return " <> String.duplicate("- ", n) <> "x" end),
    comments: quote(do: fn n -> String.duplicate("-- c\n", n) <> "return 1" end),
    locals_one_statement: quote(do: fn n -> "local v" <> repeat(n, &", v#{&1}") end),
    upvalues:
      quote(do: fn n -> repeat(n, &"local v#{&1} ") <> "return function() " <> repeat(n, &"x = v#{&1} ") <> "end" end),
    labels: quote(do: fn n -> repeat(n, &"::l#{&1}:: ") end),
    forward_gotos: quote(do: fn n -> repeat(n, &"goto l#{&1} ::l#{&1}:: ") end),
    labelled_blocks: quote(do: fn n -> repeat(n, &"do ::l#{&1}:: ") <> String.duplicate("end ", n) end),
    recursive_functions: quote(do: fn n -> repeat(n, &"local function f#{&1}() return f#{&1}() end ") end),
    nested_for_loops: quote(do: fn n -> String.duplicate("for i = 1, 2 do x = i ", n) <> String.duplicate("end ", n) end),
    nested_while_loops: quote(do: fn n -> String.duplicate("while x do y = x ", n) <> String.duplicate("end ", n) end)
  ]

  for {name, shape} <- shapes do
    test "#{name} cost about in proportion to their size" do
      shape = unquote(shape)
      small = cost(shape.(1_000))
      large = cost(shape.(8_000))

      # Eight times the source: linear is 8, quadratic is 64.
      assert large < small * 24, "#{large} reductions against #{small}"
    end
  end
end
