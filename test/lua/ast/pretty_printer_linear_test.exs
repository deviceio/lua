defmodule Lua.AST.PrettyPrinterLinearTest do
  use ExUnit.Case, async: true

  alias Lua.AST.PrettyPrinter
  alias Lua.Parser

  # Printing a program takes work in step with its size, whatever it is made of.
  # Each shape repeats one kind of node, side by side or one inside another, and
  # is printed at one size and at four times that size. Work is counted in
  # reductions, which do not depend on how busy the machine is: in step with the
  # size it grows fourfold, and with its square sixteenfold.

  defp join(n, part, between), do: Enum.map_join(1..n, between, fn _ -> part end)
  defp nest(n, open, inner, close), do: String.duplicate(open, n) <> inner <> String.duplicate(close, n)

  # {what, the size to start at, the program of a size}
  defp shapes do
    [
      {"constants", 2000, &"return #{join(&1, "nil, true, false, 1, 1.5, \"a\\n\", x", ", ")}"},
      {"varargs", 2000, &"return #{join(&1, "...", ", ")}"},
      {"a long string", 20_000, &"return \"#{String.duplicate("a\\n", &1)}\""},
      {"parentheses", 1000, &"return #{join(&1, "((f()))", ", ")}"},
      {"operators to the left", 1000, &"return #{join(&1, "a", " + ")}"},
      {"operators to the right", 1000, &"return #{join(&1, "a", " .. ")}"},
      {"negations", 500, &"return #{String.duplicate("- ", &1)}x"},
      {"negations of a chain", 500, &"return -a#{String.duplicate(".b", &1)}"},
      {"a wide table", 2000, &"return {#{join(&1, "x = 1, \"a\", [k] = v", ", ")}}"},
      {"nested tables", 200, &"return #{nest(&1, "{ 1, ", "x", " }")}"},
      {"a table with comments", 500, &"return {\n#{join(&1, "1, -- one", "\n")}\n}"},
      {"a chain of calls", 2000, &"f()#{String.duplicate("(1)", &1)}"},
      {"calls inside calls", 500, &"return #{nest(&1, "f(", "x", ")")}"},
      {"calls with two arguments inside calls", 500, &"return #{nest(&1, "f(", "x", ", 1)")}"},
      {"a chain of methods", 2000, &"a#{String.duplicate(":m(1, 2)", &1)}"},
      {"a wide call", 2000, &"f(#{join(&1, "x", ", ")})"},
      {"a chain of indexes", 2000, &"return a#{String.duplicate("[1]", &1)}"},
      {"a chain of fields", 2000, &"return a#{String.duplicate(".b", &1)}"},
      {"functions inside calls", 200, &"#{nest(&1, "f(function() ", "g()", " end, 1)")}"},
      {"assignments", 1000, &join(&1, "a, b.c = 1, 2", "\n")},
      {"locals", 1000, &join(&1, "local a, b = 1, 2", "\n")},
      {"local functions", 500, &join(&1, "local function f(a, ...) return a end", "\n")},
      {"function declarations", 500, &join(&1, "function a.b.c:d(x) end", "\n")},
      {"a long function name", 2000, &"function a#{String.duplicate(".b", &1)}() end"},
      {"calls which open with a parenthesis", 1000, &join(&1, ";(f or g)()", "\n")},
      {"one long prefix opening with a parenthesis", 2000, &"local x; (f)#{String.duplicate(".a", &1)}()"},
      {"elseifs", 500, &"if a then b() #{join(&1, "elseif a then b()", " ")} else c() end"},
      {"nested blocks", 200,
       &nest(&1, "if a then while b do repeat for i = 1, 2 do do ", "x()", " end end until c end end ")},
      {"generic loops", 500, &join(&1, "for k, v in pairs(t) do break end", "\n")},
      {"returns, gotos and labels", 500, &"#{join(&1, "do goto l end", "\n")}\n::l::\nreturn"},
      {"leading and trailing comments", 500, &join(&1, "-- before\nx() -- after", "\n")},
      {"a comment full of closing brackets", 2000, &"--[#{String.duplicate("=", 3)}[#{brackets(&1)}]===]\nreturn"}
    ]
  end

  # "]]", "]=]" and so on would each have been tried in turn.
  defp brackets(n), do: Enum.map_join(0..div(n, 20), &("]" <> String.duplicate("=", rem(&1, 40) + 4) <> "]"))

  defp work(chunk) do
    fn ->
      {:reductions, before} = Process.info(self(), :reductions)
      PrettyPrinter.print(chunk)
      {:reductions, after_printing} = Process.info(self(), :reductions)
      after_printing - before
    end
    |> Task.async()
    |> Task.await(:infinity)
  end

  defp parse(source) do
    {:ok, chunk} = Parser.parse(source)
    chunk
  end

  for index <- 0..31 do
    test "shape #{index} is printed in time in step with its size" do
      {what, n, program} = Enum.at(shapes(), unquote(index))
      {small, large} = {parse(program.(n)), parse(program.(4 * n))}
      {few, many} = {work(small), work(large)}

      assert many < 9 * few + 100_000, "#{what}: #{few} reductions, and #{many} at four times the size"
    end
  end

  test "there is a shape for every index" do
    assert length(shapes()) == 32
  end

  test "the shapes hold every kind of node the printer prints" do
    printed =
      for module <- Application.spec(:lua, :modules),
          match?("Elixir.Lua." <> _, Atom.to_string(module)),
          match?(["Lua", "AST", kind, _] when kind in ["Expr", "Statement"], Module.split(module)),
          Code.ensure_loaded?(module) and function_exported?(module, :__struct__, 0),
          into: MapSet.new(),
          do: module

    held =
      for {_what, _n, program} <- shapes(), reduce: MapSet.new() do
        held -> kinds(parse(program.(2)), held)
      end

    assert MapSet.difference(printed, held) == MapSet.new()
  end

  defp kinds(%module{} = node, held), do: kinds(Map.values(Map.from_struct(node)), MapSet.put(held, module))
  defp kinds(list, held) when is_list(list), do: Enum.reduce(list, held, &kinds/2)
  defp kinds(tuple, held) when is_tuple(tuple), do: kinds(Tuple.to_list(tuple), held)
  defp kinds(map, held) when is_map(map), do: kinds(Map.values(map), held)
  defp kinds(_other, held), do: held
end
