defmodule Lua.TableCastTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  defp eval_table(code) do
    {[table], _lua} = Lua.eval!(Lua.new(), code)
    table
  end

  defp sequence(length) do
    eval_table("local t = {} for i = 1, #{length} do t[i] = i end return t")
  end

  describe "sequences" do
    property "round trip through eval and deep_cast as the same list" do
      item =
        one_of([
          integer(),
          boolean(),
          string(:alphanumeric),
          list_of(integer(), min_length: 1, max_length: 40)
        ])

      check all(length <- integer(0..200), list <- list_of(item, length: length)) do
        lua = Lua.set!(Lua.new(), [:input], list)
        {[table], _lua} = Lua.eval!(lua, "return input")

        # An empty Lua table has no shape of its own and casts to a map.
        expected = if list == [], do: %{}, else: list

        assert Lua.Table.deep_cast(table) == expected
        assert length(Lua.Table.as_list(table)) == length
      end
    end

    test "stay in index order on both sides of 32 entries" do
      for length <- [1, 32, 33, 1000] do
        table = sequence(length)
        expected = Enum.to_list(1..length)

        assert Lua.Table.deep_cast(table) == expected
        assert Lua.Table.as_list(table) == expected
        assert Lua.Table.as_list(table, sort: true) == expected
      end
    end

    test "are cast at any size when nested" do
      table = eval_table("local t = {} for i = 1, 33 do t[i] = i end return {inner = t, {t}}")
      expected = Enum.to_list(1..33)

      assert Lua.Table.deep_cast(table) == %{"inner" => expected, 1 => [expected]}
    end
  end

  describe "tables that are not sequences" do
    test "keep every key" do
      cases = [
        {"return {1, 2, nil, 4, x = 1}", %{1 => 1, 2 => 2, 4 => 4, "x" => 1}},
        {"return {1, 2, nil, 4}", %{1 => 1, 2 => 2, 4 => 4}},
        {"return {[2] = 'b', [3] = 'c'}", %{2 => "b", 3 => "c"}},
        {"return {[0] = 'z', 'a'}", %{0 => "z", 1 => "a"}},
        {"return {[-1] = 'z', 'a'}", %{-1 => "z", 1 => "a"}},
        {"return {'a', [1.5] = 'b'}", %{1 => "a", 1.5 => "b"}},
        {"return {'a', [true] = 'b'}", %{1 => "a", true => "b"}},
        {"return {outer = {1, x = 2}}", %{"outer" => %{1 => 1, "x" => 2}}}
      ]

      for {code, expected} <- cases do
        assert Lua.Table.deep_cast(eval_table(code)) == expected, code
      end
    end

    test "keep every key past 32 entries" do
      table = eval_table("local t = {x = 'x'} for i = 1, 40 do t[i] = i end t[20] = nil return t")
      expected = Map.new(Enum.to_list(1..19) ++ Enum.to_list(21..40), &{&1, &1})

      assert Lua.Table.deep_cast(table) == Map.put(expected, "x", "x")
    end

    test "keep every value in as_list, in the given order unless sorted" do
      table = eval_table("local t = {} for i = 2, 41 do t[i] = i end return t")

      assert Lua.Table.as_list(table) == Enum.map(table, &elem(&1, 1))
      assert Lua.Table.as_list(table, sort: true) == Enum.to_list(2..41)
    end

    test "a repeated key in a hand-built list does not pass for a sequence" do
      assert Lua.Table.as_list([{2, "a"}, {2, "b"}]) == ["a", "b"]
    end
  end
end
