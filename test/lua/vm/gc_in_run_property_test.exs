defmodule Lua.VM.GCInRunPropertyTest do
  @moduledoc """
  Programs from `Lua.GCFuzz` give the same results, the same instruction counts
  and the same reachable heap with and without collections while they run.

  The short run is part of `mix test`. The long one is not:

      mix test --only gc_long test/lua/vm/gc_in_run_property_test.exs

  `GC_RUNS` sets the number of seeds in the long run.
  """
  use ExUnit.Case, async: true

  alias Lua.GCFuzz

  test "collecting while a script runs changes nothing it can observe" do
    compare_all(1..150)
  end

  @tag :gc_long
  @tag timeout: :infinity
  test "the same, over many more seeds" do
    compare_all(1000..(999 + String.to_integer(System.get_env("GC_RUNS", "10000"))))
  end

  defp compare_all(seeds) do
    seeds
    |> Task.async_stream(&GCFuzz.compare/1, timeout: :infinity, ordered: false)
    |> Enum.each(fn {:ok, result} -> assert result == :ok end)
  end
end
