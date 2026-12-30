defmodule Lua.FragmentPositionsTest do
  # Every kind of place a hole can be written, against every kind of value.
  use ExUnit.Case, async: true

  import Lua

  alias Lua.Fragment

  @guide Path.expand("../../guides/composing-lua-programs.md", __DIR__)
  @external_resource @guide

  defp values do
    [
      nil: nil,
      bool: true,
      int: 7,
      string: "total",
      list: ["a", "b"],
      map: %{a: 1},
      expr: ~LUA[1 + 1],
      var: Fragment.var("v"),
      path: Fragment.var([:t, :x]),
      call: ~LUA[f()],
      block: ~LUA[local y = 1],
      splice: Fragment.splice(["p", "q"]),
      pid: self()
    ]
  end

  defp positions do
    [
      {"return \#{}", fn v -> ~LUA[return #{v}] end},
      {"f(\#{})", fn v -> ~LUA[f(#{v})] end},
      {"{\#{}}", fn v -> ~LUA[return {#{v}}] end},
      {"{k = \#{}}", fn v -> ~LUA[return {k = #{v}}] end},
      {"{\#{} = 1}", fn v -> ~LUA[return {#{v} = 1}] end},
      {"{[\#{}] = 1}", fn v -> ~LUA"return {[#{v}] = 1}" end},
      {"\#{} on its own line", fn v -> ~LUA[#{v}] end},
      {"local \#{} = 1", fn v -> ~LUA[local #{v} = 1] end},
      {"local a, b = \#{}", fn v -> ~LUA[local a, b = #{v}] end},
      {"\#{} = 1", fn v -> ~LUA[#{v} = 1] end},
      {"a, b = \#{}", fn v -> ~LUA[a, b = #{v}] end},
      {"\#{}()", fn v -> ~LUA[#{v}()] end},
      {"t.\#{}", fn v -> ~LUA[return t.#{v}] end},
      {"t:\#{}()", fn v -> ~LUA[t:#{v}()] end},
      {"function(\#{})", fn v -> ~LUA[return function(#{v}) end] end},
      {"function \#{}()", fn v -> ~LUA[function #{v}() end] end},
      {"for \#{} in x", fn v -> ~LUA[for #{v} in x do end] end},
      {"for k in \#{}", fn v -> ~LUA[for k in #{v} do end] end},
      {"for \#{} = 1, 2", fn v -> ~LUA[for #{v} = 1, 2 do end] end},
      {"goto \#{}", fn v -> ~LUA[goto #{v} ::#{v}::] end}
    ]
  end

  # "+" builds a program which compiles; "-" is refused with a message.
  # Columns are in the order of `values/0`.
  @matrix """
  return \#{}            ++++++++++-+-
  f(\#{})                ++++++++++-+-
  {\#{}}                 ++++++++++-+-
  {k = \#{}}             ++++++++++---
  {\#{} = 1}             ---+---------
  {[\#{}] = 1}           ++++++++++---
  \#{} on its own line   +--------++--
  local \#{} = 1         ---++--+---+-
  local a, b = \#{}      ++++++++++-+-
  \#{} = 1               ---++--++--+-
  a, b = \#{}            ++++++++++-+-
  \#{}()                 ------++++---
  t.\#{}                 ---+---+-----
  t:\#{}()               ---+---+-----
  function(\#{})         ---++--+---+-
  function \#{}()        ---+---+-----
  for \#{} in x          ---++--+---+-
  for k in \#{}          ++++++++++-+-
  for \#{} = 1, 2        ---+---+-----
  goto \#{}              ---+---+-----
  """

  defp outcome(build, value) do
    case Fragment.compile(build.(value)) do
      {:ok, _} -> "+"
      {:error, %Fragment.Error{}} -> "-"
    end
  rescue
    error in [Fragment.Error] ->
      assert Exception.message(error) =~ "hole:"
      "-"
  end

  test "each position either works or says why not" do
    actual =
      Enum.map_join(positions(), fn {name, build} ->
        cells = Enum.map_join(values(), fn {_, value} -> outcome(build, value) end)
        "#{String.pad_trailing(name, 22)}#{cells}\n"
      end)

    assert actual == @matrix
  end

  test "the guide shows the same table" do
    columns = ~w(nil boolean number string list map expression `var` path call statements splice)

    rows =
      for line <- String.split(@matrix, "\n", trim: true) do
        {name, cells} = String.split_at(line, -13)
        shown = cells |> String.graphemes() |> Enum.take(12) |> Enum.map(&if &1 == "+", do: "yes", else: " ")
        "| `#{String.trim_trailing(name)}` | #{Enum.join(shown, " | ")} |"
      end

    table = Enum.join(["| Hole | #{Enum.join(columns, " | ")} |", String.duplicate("|---", 13) <> "|" | rows], "\n")
    assert File.read!(@guide) =~ table
  end

  test "names, paths and lists of names build the Lua they read as" do
    source = fn piece -> Fragment.to_source(piece) end

    assert source.(~LUA[#{"total"} = 1]) == "total = 1\n"
    assert source.(~LUA|#{["a", "b"]} = #{Fragment.splice([1, 2])}|) == "a, b = 1, 2\n"
    assert source.(~LUA|local #{["a", "b"]} = 1, 2|) == "local a, b = 1, 2\n"
    assert source.(~LUA|for #{["k", "v"]} in pairs(t) do end|) =~ "for k, v in pairs(t) do"
    assert source.(~LUA|return function(#{["a", :...]}) return ... end|) =~ "function(a, ...)"
    assert source.(~LUA|return #{Fragment.var([:http, "unit price", 1])}|) == "return http[\"unit price\"][1]\n"
  end

  test "names that cannot be what was meant are explained" do
    message = fn build ->
      error = assert_raise Fragment.Error, build
      Exception.message(error)
    end

    name = "total"
    assert message.(fn -> ~LUA[#{name}()] end) =~ ~S[use Lua.Fragment.var("total")]
    assert message.(fn -> ~LUA[#{"http.get"} = 1] end) =~ ~S|Lua.Fragment.var(["http", "get"])|
    assert message.(fn -> ~LUA|return function(#{[:..., "a"]}) end| end) =~ ":... must be the last parameter"
    assert message.(fn -> ~LUA|local #{[]} = 1| end) =~ "at least one name"
    assert message.(fn -> ~LUA|a = #{Fragment.splice([])}| end) =~ "at least one value to assign"
    assert_raise ArgumentError, ~r/pass a list: \["http", "get"\]/, fn -> Fragment.var("http.get") end
  end
end
