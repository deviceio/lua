defmodule Lua.AST.PrettyPrinterRoundTripTest do
  @moduledoc """
  Printed source parses back to the AST it was printed from, wherever an
  expression is called, indexed or used as a method receiver.

  Lua 5.3 §3.4.10 allows those suffixes on a name or a parenthesised
  expression only, so anything else in that position needs parentheses.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Lua.AST.Builder, except: [property: 2, string: 1]

  alias Lua.AST.Builder
  alias Lua.AST.PrettyPrinter
  alias Lua.Parser

  defp strip_meta(%_{} = struct) do
    struct |> Map.from_struct() |> Map.delete(:meta) |> strip_meta() |> Map.put(:__struct__, struct.__struct__)
  end

  defp strip_meta(map) when is_map(map), do: Map.new(map, fn {k, v} -> {k, strip_meta(v)} end)
  defp strip_meta(list) when is_list(list), do: Enum.map(list, &strip_meta/1)
  defp strip_meta(tuple) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> strip_meta() |> List.to_tuple()
  defp strip_meta(other), do: other

  defp assert_round_trip(ast) do
    code = PrettyPrinter.print(ast)
    assert {:ok, reparsed} = Parser.parse(code), code
    assert strip_meta(reparsed) == strip_meta(ast), code
  end

  describe "source that needs parentheses around a prefix" do
    for source <- [
          ~S|return ("abc"):upper()|,
          ~S|return ("abc").len|,
          ~S|return ("abc")[1]|,
          ~S|return ("abc")()|,
          ~S|return (1)()|,
          ~S|return (1.5).x|,
          ~S|return (nil).x|,
          ~S|return (true)[1]|,
          ~S|return ({1, 2})[1]|,
          ~S|return ({}):f()|,
          "return (function()\nend)()",
          ~S|return (a .. b):upper()|,
          ~S|return (-a).x|,
          ~S|return (...).x|,
          ~S|("abc"):upper()|,
          ~S|("abc").x = 1|,
          "x = y\n;(\"abc\"):upper()",
          "f()\n;(g or h)()",
          "x = y\n;(\"abc\").field[1] = 2",
          "x = y\n-- why\n;(\"abc\"):upper()"
        ] do
      test "round-trips #{inspect(source)}" do
        {:ok, ast} = Parser.parse(unquote(source))
        assert_round_trip(ast)
      end
    end

    test "prints a method call on a string literal so that it runs" do
      {:ok, ast} = Parser.parse(~S|return ("abc"):upper()|)
      code = PrettyPrinter.print(ast)

      assert code == "return (\"abc\"):upper()\n"
      assert {["ABC"], _} = Lua.eval!(Lua.new(), code)
    end
  end

  property "statements with any expression in prefix position round-trip" do
    check all(stmts <- list_of(statement(), min_length: 1, max_length: 4)) do
      assert_round_trip(chunk(stmts))
    end
  end

  defp name, do: member_of(["a", "b", "f", "value"])

  defp literal do
    one_of([
      constant(nil_lit()),
      map(boolean(), &bool/1),
      map(non_negative_integer(), &number/1),
      map(member_of([0.5, 1.0, 2.25]), &number/1),
      map(string([?a..?z, ?", ?', ?\\, ?\n, ?\t, ?\s]), &Builder.string/1),
      constant(table([])),
      map(non_negative_integer(), &table([{:list, number(&1)}])),
      constant(function_expr([], [])),
      map(name(), &var/1),
      map(name(), &binop(:concat, var(&1), Builder.string("x"))),
      map(name(), &unop(:neg, var(&1))),
      map(name(), &unop(:not, var(&1)))
    ])
  end

  defp expression, do: tree(literal(), &suffixed/1)

  defp suffixed(inner) do
    one_of([
      map({inner, list_of(inner, max_length: 2)}, fn {func, args} -> call(func, args) end),
      map({inner, name(), list_of(inner, max_length: 2)}, fn {obj, method, args} ->
        method_call(obj, method, args)
      end),
      map({inner, inner}, fn {table, key} -> index(table, key) end),
      map({inner, name()}, fn {table, field} -> Builder.property(table, field) end)
    ])
  end

  defp statement do
    one_of([
      map({expression(), list_of(expression(), max_length: 2)}, fn {func, args} ->
        call_stmt(call(func, args))
      end),
      map({expression(), name()}, fn {obj, method} -> call_stmt(method_call(obj, method, [])) end),
      map({expression(), name(), expression()}, fn {table, field, value} ->
        assign([Builder.property(table, field)], [value])
      end),
      map({name(), expression()}, fn {target, value} -> assign([var(target)], [value]) end)
    ])
  end
end
