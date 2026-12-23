defmodule Lua.VM.SpecialFloatPropertyTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  # Infinity and NaN are atoms, and Elixir term order puts atoms above numbers,
  # so these pin every ordering against the IEEE 754 rules.

  defp number do
    one_of([
      member_of([:inf, :neg_inf, :nan]),
      integer(),
      float(),
      member_of([0, 0.0, 9_223_372_036_854_775_807, -9_223_372_036_854_775_808, 1.7976931348623157e308])
    ])
  end

  defp rank(:neg_inf), do: {0, 0}
  defp rank(:inf), do: {2, 0}
  defp rank(number), do: {1, number}

  defp less(a, b), do: a != :nan and b != :nan and rank(a) < rank(b)
  defp equal(a, b), do: a != :nan and b != :nan and rank(a) == rank(b)

  # Loaded once per test; the second function compares through branches, which
  # compile to other instructions than comparisons used as values.
  setup_all do
    {[ordered, branched], lua} =
      Lua.eval!(
        """
        return function(a, b)
          return a < b, a <= b, a > b, a >= b, a == b, a ~= b
        end, function(a, b)
          local r = {false, false, false, false, false, false}
          if a < b then r[1] = true end
          if a <= b then r[2] = true end
          if a > b then r[3] = true end
          if a >= b then r[4] = true end
          if a == b then r[5] = true end
          if a ~= b then r[6] = true end
          return table.unpack(r)
        end
        """,
        decode: false
      )

    %{lua: lua, functions: [ordered, branched]}
  end

  property "comparisons follow IEEE 754", %{lua: lua, functions: functions} do
    check all(a <- number(), b <- number()) do
      expected = [
        less(a, b),
        less(a, b) or equal(a, b),
        less(b, a),
        less(b, a) or equal(a, b),
        equal(a, b),
        not equal(a, b)
      ]

      for function <- functions do
        assert {:ok, ^expected, _lua} = Lua.call_function(lua, function, [a, b])
      end
    end
  end

  property "table.sort, math.max and math.min order the infinities as numbers" do
    check all(numbers <- list_of(filter(number(), &(&1 != :nan)), min_length: 1, max_length: 12)) do
      {[sorted, max, min], _lua} =
        Lua.new()
        |> Lua.set!([:t], numbers)
        |> Lua.eval!("""
        local copy = {table.unpack(t)}
        table.sort(copy)
        return copy, math.max(table.unpack(t)), math.min(table.unpack(t))
        """)

      expected = Enum.sort_by(numbers, &rank/1)

      assert Enum.map(sorted, fn {_, v} -> rank(v) end) == Enum.map(expected, &rank/1)
      assert rank(max) == rank(List.last(expected))
      assert rank(min) == rank(hd(expected))
    end
  end
end
