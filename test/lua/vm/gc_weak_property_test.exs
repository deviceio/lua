defmodule Lua.VM.GCWeakPropertyTest do
  @moduledoc """
  Random object graphs hung in weak tables: the entries a full collection leaves
  have to be those of a model that computes reachability by itself.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  @objects 7

  defp index, do: integer(1..@objects)
  defp pairs_of(max), do: list_of({index(), index()}, max_length: max)

  defp weak_table, do: {member_of(["k", "v", "kv"]), pairs_of(8)}

  defp world do
    fixed_map(%{
      roots: list_of(index(), max_length: 3),
      edges: pairs_of(6),
      weak: list_of(weak_table(), min_length: 1, max_length: 3)
    })
  end

  defp program(%{roots: roots, edges: edges, weak: weak}) do
    [
      "local o = {} for i = 1, #{@objects} do o[i] = {id = i} end",
      for({{from, to}, n} <- Enum.with_index(edges), do: "o[#{from}][#{n + 1}] = o[#{to}]"),
      "W = {}",
      for({{mode, entries}, n} <- Enum.with_index(weak, 1)) do
        [
          "W[#{n}] = setmetatable({}, {__mode = '#{mode}'})",
          for({k, v} <- entries, do: "W[#{n}][o[#{k}]] = o[#{v}]")
        ]
      end,
      "R = {}",
      for(root <- roots, do: "R[#R + 1] = o[#{root}]")
    ]
    |> List.flatten()
    |> Enum.join("\n")
  end

  # Entries of each weak table as `{mode, %{key => value}}`.
  defp entries(weak), do: for({mode, list} <- weak, do: {mode, Map.new(list)})

  defp reached(seen, edges, weak) do
    strong = for {from, to} <- edges, from in seen, do: to

    held =
      for {mode, entries} <- weak, {k, v} <- entries, mode != "kv" do
        case mode do
          "v" -> k
          "k" -> if k in seen, do: v
        end
      end

    next = MapSet.union(seen, MapSet.new(Enum.reject(strong ++ held, &is_nil/1)))
    if MapSet.equal?(next, seen), do: seen, else: reached(next, edges, weak)
  end

  defp model(%{roots: roots, edges: edges, weak: weak}) do
    weak = entries(weak)
    live = reached(MapSet.new(roots), edges, weak)

    for {{_mode, entries}, n} <- Enum.with_index(weak, 1), {k, v} <- entries, k in live, v in live, uniq: true do
      "#{n}:#{k}>#{v}"
    end
  end

  @read """
  local out = {}
  for n, w in ipairs(W) do
    for k, v in pairs(w) do out[#out + 1] = n .. ":" .. k.id .. ">" .. v.id end
  end
  return table.concat(out, " ")
  """

  property "a full collection keeps exactly the entries the model keeps" do
    check all(world <- world(), max_runs: 300) do
      {_, lua} = Lua.eval!(Lua.new(gc: :auto), program(world))
      collected = Lua.gc(lua, mode: :major)
      Lua.GCCheck.collected!(lua.state, collected.state, [], :major)
      {[out], _lua} = Lua.eval!(collected, @read)

      assert out |> String.split() |> Enum.sort() == Enum.sort(model(world))
    end
  end
end
