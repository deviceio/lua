# Run with: MIX_ENV=benchmark mix run benchmarks/encode_decode_benchee.exs
#
# `Lua.encode!/2` and `Lua.decode!/2` under Benchee, over the shapes of
# `encode_decode.exs` at a small and a large size. That script splits the cost
# per element with its own timer; this one gives the medians to compare two
# releases by.

Code.require_file("helpers.exs", __DIR__)

defmodule EncodeDecodeShapes do
  @moduledoc false

  def nested_chain(0), do: %{"leaf" => true}
  def nested_chain(d), do: %{"depth" => d, "child" => nested_chain(d - 1)}

  def original_nested do
    %{
      "name" => "benchmark contact",
      "fields" => Map.new(1..20, fn i -> {"field_#{i}", "value #{i}"} end),
      "tags" => Enum.map(1..50, &"tag-#{&1}"),
      "meta" => %{"a" => 1, "b" => true, "c" => 3.14}
    }
  end

  def sized(n) do
    [
      {"int_list", Enum.to_list(1..n)},
      {"float_list", Enum.map(1..n, &(&1 * 1.5))},
      {"bool_list", Enum.map(1..n, &(rem(&1, 2) == 0))},
      {"short_string_list", Enum.map(1..n, &"s#{&1}")},
      {"long_string_list", Enum.map(1..n, &(String.duplicate("x", 200) <> Integer.to_string(&1)))},
      {"string_map", Map.new(1..n, &{"key_#{&1}", &1})},
      {"int_map", Map.new(1..n, &{&1, &1})},
      {"record_list",
       Enum.map(1..n, &%{"id" => &1, "name" => "contact #{&1}", "active" => rem(&1, 2) == 0, "score" => &1 * 1.5})}
    ]
  end
end

base = Lua.new()

shapes =
  for n <- Bench.encode_sizes(), {name, term} <- EncodeDecodeShapes.sized(n) do
    {"#{name} #{n}", term}
  end

shapes =
  shapes ++
    for(d <- [4, 64, 256], do: {"nested_chain #{d}", EncodeDecodeShapes.nested_chain(d)}) ++
    [{"original_nested", EncodeDecodeShapes.original_nested()}]

jobs =
  Enum.reduce(shapes, %{}, fn {name, term}, jobs ->
    {encoded, state} = Lua.encode!(base, term)

    jobs
    |> Map.put("encode #{name}", fn -> Lua.encode!(base, term) end)
    |> Map.put("decode #{name}", fn -> Lua.decode!(state, encoded) end)
  end)

Bench.banner("encode!/decode!")

Benchee.run(jobs, Bench.opts())
