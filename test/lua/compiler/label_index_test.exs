defmodule Lua.Compiler.LabelIndexTest do
  use ExUnit.Case, async: true

  alias Lua.Compiler.LabelIndex

  test "picks the nearest visible label after the goto, else the nearest before it" do
    index = LabelIndex.new([{"a", [], 1, :first}, {"a", [], 5, :second}, {"a", [], 9, :third}])

    assert LabelIndex.nearest(index, "a", [], 3) == {:ok, 5, :second}
    assert LabelIndex.nearest(index, "a", [], 7) == {:ok, 9, :third}
    assert LabelIndex.nearest(index, "a", [], 12) == {:ok, 9, :third}
    assert LabelIndex.nearest(index, "a", [], 0) == {:ok, 1, :first}
    assert LabelIndex.nearest(index, "b", [], 0) == :error
  end

  test "sees only labels in the goto's block or one enclosing it" do
    index =
      LabelIndex.new([
        {"a", [], 2, :outer},
        {"a", [1], 4, :enclosing},
        {"a", [2, 1], 6, :nested},
        {"a", [3], 8, :sibling}
      ])

    assert LabelIndex.nearest(index, "a", [1], 0) == {:ok, 4, :enclosing}
    assert LabelIndex.nearest(index, "a", [1], 3) == {:ok, 4, :enclosing}
    assert LabelIndex.nearest(index, "a", [1], 7) == {:ok, 4, :enclosing}
    assert LabelIndex.nearest(index, "a", [], 3) == {:ok, 2, :outer}
  end
end
