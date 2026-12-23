defmodule Lua.VM.FunctionSizeTest do
  @moduledoc """
  Pins that a script cannot, through a host combinator, build a function that
  takes exponential time to hash, compare or print.
  """

  use ExUnit.Case, async: true

  alias Lua.VM.Display

  # Far above what any operation here costs, far below one walk of forty
  # shared layers.
  @max_reductions 1_000_000

  defp compose([f, g], lua) do
    {fun, lua} =
      Lua.encode!(lua, fn args, l ->
        {result, l} = Lua.call_function!(l, g, args)
        Lua.call_function!(l, f, result)
      end)

    {[fun], lua}
  end

  defp new, do: Lua.set!(Lua.new(max_instructions: 10_000), [:compose], &compose/2)

  defp nested(name, levels) do
    "#{name} = function(x) return x end for i = 1, #{levels} do #{name} = compose(#{name}, #{name}) end "
  end

  defp allowed?(levels) do
    Lua.eval!(new(), nested("f", levels))
    true
  rescue
    Lua.RuntimeException -> false
  end

  defp deepest_allowed, do: 1..40 |> Enum.take_while(&allowed?/1) |> List.last()

  defp reductions(work) do
    {:reductions, before} = Process.info(self(), :reductions)
    result = work.()
    {:reductions, now} = Process.info(self(), :reductions)
    {result, now - before}
  end

  test "a function that captures another twice over, forty layers deep, is refused" do
    {error, used} =
      reductions(fn ->
        assert_raise Lua.RuntimeException, fn -> Lua.eval!(new(), nested("f", 40)) end
      end)

    assert Exception.message(error) =~ "captures other functions too many times over"
    assert used < 10 * @max_reductions
  end

  test "every operation on the most shared function that is made is cheap" do
    levels = deepest_allowed()
    assert levels in 4..20

    {_, lua} = Lua.eval!(new(), nested("f", levels) <> nested("g", levels))

    scripts = [
      {"local t = {} t[f] = 1 return t[f]", [1]},
      {"local t = {} for i = 1, 40 do t['k' .. i] = i end t[f] = 1 return t[f], next({[f] = 2}, nil) ~= nil", [1, true]},
      {"return f == f, f == g, f ~= g, rawequal(f, g)", nil},
      {"return tostring(f) == tostring(f)", [true]},
      {"return #string.format('%s', f) > 0", [true]},
      {"return select('#', pcall(error, f))", [2]}
    ]

    for {script, expected} <- scripts do
      {{results, _}, used} = reductions(fn -> Lua.eval!(lua, script) end)

      if expected, do: assert(results == expected, script)
      assert used < @max_reductions, "#{script}: #{used} reductions"
    end
  end

  test "a long chain of functions that each capture one other is made" do
    script = """
    local f = function(x) return x end
    local noop = function(x) return x end
    for i = 1, 300 do f = compose(f, noop) end
    local t = {[f] = 'found'}
    return f(1), t[f]
    """

    assert {[1, "found"], _} = Lua.eval!(Lua.set!(Lua.new(), [:compose], &compose/2), script)
  end

  test "a callback over a large term is made once, and refused when combined with itself" do
    data = Map.new(1..50_000, &{&1, &1})
    lua = Lua.set!(new(), [:lookup], fn [key] -> [data[key]] end)
    lua = Lua.set!(lua, [:memoize], fn [f], l -> compose([f, f], l) end)

    lua =
      Lua.set!(lua, [:once], fn [f], l ->
        {fun, l} = Lua.encode!(l, fn args, l -> Lua.call_function!(l, f, args) end)
        {[fun], l}
      end)

    assert {[7], _} = Lua.eval!(lua, "return once(once(lookup))(7)")
    assert_raise Lua.RuntimeException, ~r/too many times over/, fn -> Lua.eval!(lua, "return memoize(lookup)") end
  end

  test "host callbacks that close over the state they were set on are all made" do
    lua =
      Enum.reduce(1..30, Lua.new(), fn i, lua ->
        Lua.set!(lua, ["callback#{i}"], fn _args -> [map_size(lua.state.tables)] end)
      end)

    assert {[true], _} = Lua.eval!(lua, "return callback30() > 0")
  end

  test "a callback that closes over the running state is measured with the functions in it" do
    over_state = fn [f], lua ->
      {fun, lua} = Lua.encode!(lua, fn args -> elem(Lua.call_function!(lua, f, args), 0) end)
      {[fun], lua}
    end

    script = "local f = function(x) return x end for i = 1, 40 do G = f f = over_state(f) end"

    assert_raise Lua.RuntimeException, ~r/too many times over/, fn ->
      Lua.eval!(Lua.set!(new(), [:over_state], over_state), script)
    end
  end

  test "a large value beside the captured functions does not hide them" do
    beside = fn [f, g, label], lua ->
      {fun, lua} =
        Lua.encode!(lua, fn args, l ->
          _ = label
          {result, l} = Lua.call_function!(l, g, args)
          Lua.call_function!(l, f, result)
        end)

      {[fun], lua}
    end

    script =
      "local s = string.rep('x', 2000000) local f = function(x) return x end for i = 1, 40 do f = beside(f, f, s) end"

    assert_raise Lua.RuntimeException, ~r/too many times over/, fn ->
      Lua.eval!(Lua.set!(Lua.new(), [:beside], beside), script)
    end
  end

  test "a big integer counts for its digits" do
    # Built at run time: a constant would be a literal, not a captured value.
    big = Bitwise.bsl(1, Enum.random([64_000]))
    {fun, lua} = Lua.encode!(Lua.new(), fn _ -> [big] end)
    pair = fn f, g -> fn _ -> [f, g] end end

    assert_raise Lua.RuntimeException, ~r/too many times over/, fn ->
      Enum.reduce(1..10, {fun, lua}, fn _, {f, lua} -> Lua.encode!(lua, pair.(f, f)) end)
    end
  end

  test "a callback over more than can be looked at is refused" do
    shared = Enum.reduce(1..40, :leaf, fn _, term -> {term, term} end)

    assert_raise Lua.RuntimeException, ~r/captures more than/, fn ->
      Lua.set!(Lua.new(), [:f], fn _ -> [shared == :leaf] end)
    end
  end

  test "wrapping the same Elixir function twice gives one Lua value" do
    f = fn args -> args end
    {first, lua} = Lua.encode!(Lua.new(), f)
    {second, _lua} = Lua.encode!(lua, f)

    assert Display.unwrap(first) == Display.unwrap(second)
  end
end
