defmodule Website.BoundedTextTest do
  use ExUnit.Case, async: true

  alias Website.BoundedText

  test "joins values that fit" do
    assert BoundedText.join([1, 2, 3], ", ", 100, &Integer.to_string/1) == "1, 2, 3"
    assert BoundedText.join([], ", ", 100, &Integer.to_string/1) == ""
    assert BoundedText.join(["", "", ""], "\t", 100, & &1) == "\t\t"
  end

  test "never returns more than the limit" do
    big = String.duplicate("x", 100_000)
    values = List.duplicate(big, 1_000)

    assert byte_size(BoundedText.join(values, "\t", 250_000, & &1)) == 250_000
    assert BoundedText.join(["ab", "cd"], "--", 3, & &1) == "ab-"
  end

  test "stops converting values once the budget is spent" do
    count = fn value ->
      send(self(), :converted)
      value
    end

    BoundedText.join(List.duplicate("abcd", 1_000), "", 10, count)

    assert length(Process.info(self(), :messages) |> elem(1)) == 3
  end

  test "keeps no reference to the string it cut" do
    big = String.duplicate("x", 1_000_000)
    cut = BoundedText.join([big], "", 10, & &1)

    assert :binary.referenced_byte_size(cut) < 1_000
  end
end
