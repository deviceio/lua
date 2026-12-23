defmodule Lua.VM.FunctionSizeTest do
  @moduledoc """
  Pins what bounds the functions a script makes through a host callback that
  wraps the functions it is given: how much each may capture twice over, that
  measuring is charged to the script, and that a host is not refused.
  """

  use ExUnit.Case, async: true

  alias Lua.VM.Display
  # Far above what any operation here costs, far below one walk of forty
  # shared layers.
  alias Lua.VM.FunctionSize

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

  # What a walk of `term` visits, by every path, as a hash would.
  defp record(fun, hint \\ nil), do: fun |> FunctionSize.measure(:infinity, hint) |> elem(0)

  defp catalog(n) do
    Map.new(1..n, &{"sku-#{&1}", %{id: &1, name: "Product #{&1}", price: &1 * 1.5, tags: ["a", "b"]}})
  end

  # Sets `sequence(functions)`, which returns one function that applies them in turn.
  defp with_sequence(lua) do
    Lua.set!(lua, [:sequence], fn [table], l ->
      functions = for {_, f} <- Lua.decode!(l, table), do: f

      {fun, l} =
        Lua.encode!(l, fn args, l ->
          Enum.reduce(functions, {args, l}, fn f, {args, l} -> Lua.call_function!(l, f, args) end)
        end)

      {[fun], l}
    end)
  end

  defp eval!(lua, script), do: lua |> Lua.eval!(script) |> elem(0)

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
    lua = Lua.new(max_shared_function_words: 100_000)
    lua = Lua.set!(lua, [:lookup], fn [key] -> [data[key]] end)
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
      "local s = string.rep('x', 9000000) local f = function(x) return x end for i = 1, 40 do f = beside(f, f, s) end"

    assert_raise Lua.RuntimeException, ~r/too many times over/, fn ->
      Lua.eval!(Lua.set!(Lua.new(), [:beside], beside), script)
    end
  end

  test "a big integer counts for its digits" do
    # Built at run time: a constant would be a literal, not a captured value.
    big = Bitwise.bsl(1, Enum.random([640_000]))
    pair = fn [f, g], lua -> then(Lua.encode!(lua, fn _ -> [f, g] end), fn {fun, lua} -> {[fun], lua} end) end

    lua = Lua.set!(Lua.new(), [:pair], pair)
    lua = Lua.set!(lua, [:big], fn _ -> [big] end)

    assert_raise Lua.RuntimeException, ~r/too many times over/, fn ->
      Lua.eval!(lua, "local f = big for i = 1, 10 do f = pair(f, f) end")
    end
  end

  test "a function made while a script runs is refused when it captures too many terms" do
    shared = Enum.reduce(1..40, :leaf, fn _, term -> {term, term} end)

    make = fn _args, lua ->
      {fun, lua} = Lua.encode!(lua, fn _ -> [shared == :leaf] end)
      {[fun], lua}
    end

    assert_raise Lua.RuntimeException, ~r/captures more than :max_function_terms \(4000000\) terms/, fn ->
      Lua.eval!(Lua.set!(Lua.new(), [:make], make), "return make()")
    end
  end

  describe "a function the host makes while nothing runs" do
    test "is made, whatever it captures" do
      shared = Enum.reduce(1..40, :leaf, fn _, term -> {term, term} end)
      lua = Lua.set!(Lua.new(max_shared_function_words: 1, max_function_terms: 1), [:f], fn _ -> [shared == :leaf] end)

      assert eval!(lua, "return f()") == [false]
    end

    test "can be captured once by a function a script makes, and not twice" do
      data = Map.new(1..2_000_000, &{&1, &1})

      lua =
        Lua.new()
        |> with_sequence()
        |> Lua.set!([:lookup], fn [key] -> [data[key]] end)

      assert eval!(lua, "return sequence({lookup})(7)") == [7]

      assert_raise Lua.RuntimeException, ~r/captures more than|too many times over/, fn ->
        Lua.eval!(lua, "return sequence({lookup, lookup})")
      end
    end
  end

  describe "ordinary hosts" do
    test "three handlers over one catalog are combined" do
      products = catalog(2_000)

      lua =
        Lua.new()
        |> with_sequence()
        |> Lua.set!([:price], fn [key] -> [products[key].price] end)
        |> Lua.set!([:tax], fn [price] -> [price * map_size(products) / map_size(products)] end)
        |> Lua.set!([:label], fn [price] -> ["#{price} of #{map_size(products)}"] end)

      assert eval!(lua, "return sequence({price, tax, label})('sku-7')") == ["10.5 of 2000"]
    end

    test "one handler is listed five times" do
      products = catalog(5_000)

      lua =
        Lua.new()
        |> with_sequence()
        |> Lua.set!([:handle], fn [key] -> [if(map_size(products) > 0, do: key)] end)

      assert eval!(lua, "return sequence({handle, handle, handle, handle, handle})('x')") == ["x"]
    end

    test "callbacks close over the state they are set on, and another returns a function" do
      lua =
        Enum.reduce(1..8, Lua.new(), fn i, lua ->
          Lua.set!(lua, ["config#{i}"], fn _ -> [Lua.get!(lua, [:_VERSION])] end)
        end)

      lua =
        Lua.set!(lua, [:defer], fn [f], l ->
          {fun, l} = Lua.encode!(l, fn args -> elem(Lua.call_function!(l, f, args), 0) end)
          {[fun], l}
        end)

      assert eval!(lua, "return defer(function(x) return x + 1 end)(1)") == [2]
    end

    test "one lookup over a large catalog is set and called" do
      products = catalog(100_000)
      lua = Lua.set!(Lua.new(), [:price], fn [key] -> [products[key].price] end)

      assert eval!(lua, "return price('sku-7')") == [10.5]
    end

    test "a function is returned while the script holds many rows" do
      lua =
        Lua.set!(Lua.new(), [:defer], fn [f], l ->
          {fun, l} = Lua.encode!(l, fn args -> elem(Lua.call_function!(l, f, args), 0) end)
          {[fun], l}
        end)

      script = "rows = {} for i = 1, 100000 do rows[i] = {id = i} end return defer(function(x) return x + 1 end)(1)"

      assert eval!(lua, script) == [2]
    end

    test "a refusal is catchable by the script" do
      lua = [max_shared_function_words: 1_000] |> Lua.new() |> with_sequence()
      data = Map.new(1..1_000, &{&1, &1})
      lua = Lua.set!(lua, [:lookup], fn [key] -> [data[key]] end)

      assert eval!(lua, "return (pcall(sequence, {lookup, lookup}))") == [false]
    end
  end

  describe "measuring is charged to the instruction budget" do
    # Each call wraps the same large Lua function.
    defp with_once(opts) do
      opts
      |> Lua.new()
      |> Lua.set!([:once], fn [f], l ->
        {fun, l} = Lua.encode!(l, fn args, l -> Lua.call_function!(l, f, args) end)
        {[fun], l}
      end)
    end

    defp large_function(name) do
      "local function #{name}(x) " <> String.duplicate("x = x + 1 ", 2_000) <> "return x end "
    end

    test "a function wrapped over and over runs the budget out" do
      script = large_function("big") <> "for i = 1, 5000 do local g = once(big) end"

      assert_raise Lua.RuntimeException, ~r/instruction budget exceeded/, fn ->
        Lua.eval!(with_once(max_instructions: 100_000), script)
      end
    end

    test "through set! as well" do
      lua =
        Lua.set!(Lua.new(max_instructions: 100_000), [:once], fn [f], l ->
          {[], Lua.set!(l, [:made], fn args, l -> Lua.call_function!(l, f, args) end)}
        end)

      script = large_function("big") <> "for i = 1, 5000 do once(big) end"

      assert_raise Lua.RuntimeException, ~r/instruction budget exceeded/, fn -> Lua.eval!(lua, script) end
    end

    test "a refusal that the script catches stays charged" do
      lua =
        Lua.set!(Lua.new(max_instructions: 200_000, max_function_terms: 50_000), [:bind], fn [table], l ->
          rows = Lua.decode!(l, table)
          {fun, l} = Lua.encode!(l, fn _ -> [length(rows)] end)
          {[fun], l}
        end)

      setup = "local t = {} for i = 1, 20000 do t[i] = i end "

      assert eval!(lua, setup <> "return (pcall(bind, t))") == [false]

      assert_raise Lua.RuntimeException, ~r/instruction budget exceeded/, fn ->
        Lua.eval!(lua, setup <> "for i = 1, 200 do pcall(bind, t) end")
      end
    end

    test "a callback does not pay again for data it captured itself" do
      data = Map.new(1..10_000, &{&1, &1})

      lua =
        Lua.set!(Lua.new(max_instructions: 100_000), [:open], fn _args, l ->
          {fun, l} = Lua.encode!(l, fn [key] -> [data[key]] end)
          {[fun], l}
        end)

      assert eval!(lua, "local f for i = 1, 1000 do f = open() end return f(7)") == [7]
    end
  end

  describe "a paginator whose next page reads the lua it was called with" do
    defp next_page(lua, number, keep) do
      held = keep.(lua)

      Lua.encode!(lua, fn _, l ->
        size = Lua.get!(if(is_struct(held, Lua), do: held, else: held.lua), [:page_size])
        {next, l} = next_page(l, number + 1, keep)
        {[number * size, next], l}
      end)
    end

    # The lua each page holds, as it is or inside a term large enough to be
    # recorded on its own.
    for {shape, keep} <- [
          {"the lua itself", quote(do: fn lua -> lua end)},
          {"a map holding the lua", quote(do: fn lua -> Map.put(Map.new(1..100, &{&1, &1}), :lua, lua) end)}
        ],
        {kind, declare} <- [global: "", local: "local "] do
      test "is made for every page, #{shape} held, next_page a #{kind}" do
        keep = unquote(keep)

        lua =
          Lua.new()
          |> Lua.set!([:page_size], 5)
          |> Lua.set!([:open], fn _, l ->
            {first, l} = next_page(l, 1, keep)
            {[first], l}
          end)

        script = """
        #{unquote(declare)}next_page = open()
        local number
        for i = 1, 200 do number, next_page = next_page() end
        return number > 0
        """

        {result, used} = reductions(fn -> eval!(lua, script) end)

        assert result == [true]
        assert used < 10 * @max_reductions
      end
    end
  end

  test "a combinator that wraps into another %Lua{} is refused" do
    other = Lua.new()

    compose = fn [f, g], lua ->
      {fun, _other} = Lua.encode!(other, fn _ -> [f, g] end)
      {[fun], lua}
    end

    lua = Lua.set!(Lua.new(max_instructions: 10_000), [:compose], compose)

    {error, used} =
      reductions(fn -> assert_raise Lua.RuntimeException, fn -> Lua.eval!(lua, nested("f", 40)) end end)

    assert Exception.message(error) =~ "captures other functions too many times over"
    assert used < 10 * @max_reductions
  end

  test "the walk stops where the instruction budget does" do
    make = fn _args, lua ->
      # Twenty million terms by every path, in few words.
      data = List.duplicate(Enum.to_list(1..1_000), 20_000)
      {fun, lua} = Lua.encode!(lua, fn _ -> [length(data)] end)
      {[fun], lua}
    end

    lua = [max_function_terms: :infinity, max_instructions: 10_000] |> Lua.new() |> Lua.set!([:make], make)

    {_, used} =
      reductions(fn ->
        assert_raise Lua.RuntimeException, ~r/instruction budget exceeded/, fn -> Lua.eval!(lua, "return make()") end
      end)

    assert used < @max_reductions
  end

  test "what is recorded does not depend on where the data was seen before" do
    data = Map.new(1..1_000, &{&1, &1})
    nested = [data, {data, "beside"}]
    outer = fn -> {data, nested} end
    inner = fn -> {nested, data, 1} end

    assert record(inner, FunctionSize.hint(outer, record(outer))) == record(inner)
  end

  test "a function returned by a callback is equal on every call" do
    data = Map.new(1..1_000, &{&1, &1})
    fun = fn [key] -> [data[key]] end
    lua = Lua.set!(Lua.new(), [:open], fn _args, l -> then(Lua.encode!(l, fun), fn {f, l} -> {[f], l} end) end)
    {host, lua} = Lua.encode!(lua, fun)
    lua = Lua.set!(lua, [:host], host)

    assert eval!(lua, "return open() == open(), open() == host") == [true, true]
  end

  test "a refusal that stops short charges only what was looked at" do
    data = 0 |> List.duplicate(20_000) |> List.to_tuple()

    make = fn _args, lua ->
      {function, lua} = Lua.encode!(lua, fn [i] -> [elem(data, i)] end)
      {[function], lua}
    end

    lua = [max_function_terms: 16_000, max_instructions: 10_000] |> Lua.new() |> Lua.set!([:make], make)

    assert eval!(lua, "for i = 1, 20 do pcall(make) end return true") == [true]
  end

  test "a function made without limits counts as large in a state that has them" do
    unlimited = Lua.new(max_shared_function_words: :infinity, max_function_terms: :infinity)
    data = Enum.to_list(1..20_000)
    {unmeasured, _} = Lua.encode!(unlimited, fn _ -> [length(data)] end)

    lua = [max_instructions: 100_000] |> Lua.new() |> Lua.set!([:data], unmeasured)

    lua =
      Lua.set!(lua, [:both], fn [f, g], lua ->
        {function, lua} = Lua.encode!(lua, fn _ -> [f, g] end)
        {[function], lua}
      end)

    assert_raise Lua.RuntimeException, ~r/:max_shared_function_words/, fn -> eval!(lua, "return both(data, data)") end
    assert eval!(lua, "return type(both(data, print))") == ["function"]
  end

  describe "tostring of a function" do
    # Each closes over the state the ones before are set on, so the last holds
    # the first along 2^21 paths.
    defp snapshots(count) do
      Enum.reduce(1..count, Lua.new(), fn i, lua ->
        Lua.set!(lua, ["callback#{i}"], fn _ -> [map_size(lua.state.tables)] end)
      end)
    end

    test "is cheap however much the function holds along shared paths" do
      lua = snapshots(30)

      {[printed], used} = reductions(fn -> eval!(lua, "return tostring(callback30)") end)

      assert printed =~ ~r/\Afunction: builtin: 0x[0-9A-F]{14}\z/
      assert used < @max_reductions
    end

    test "tells small functions apart however deep they differ" do
      handler = fn id -> fn _ -> [inspect(id)] end end

      printed = fn id ->
        Lua.new() |> Lua.set!(["handler"], handler.(id)) |> eval!("return tostring(handler)")
      end

      assert printed.(%{user: %{profile: %{id: 1}}}) != printed.(%{user: %{profile: %{id: 2}}})
    end

    test "is stable in a state and equal in states built the same way" do
      script = "return tostring(callback3), tostring(callback3), tostring(callback4)"
      [first, again, other] = eval!(snapshots(4), script)

      assert first == again
      assert first != other
      assert eval!(snapshots(4), script) == [first, again, other]
    end
  end

  for option <- [:max_shared_function_words, :max_function_terms] do
    test "#{option} takes a positive integer or :infinity" do
      assert %Lua{} = Lua.new([{unquote(option), :infinity}])
      assert %Lua{} = Lua.new([{unquote(option), 10}])

      for bad <- [0, -1, 1.5, "10", nil] do
        assert_raise ArgumentError, ~r/#{unquote(option)} must be a positive integer or :infinity/, fn ->
          Lua.new([{unquote(option), bad}])
        end
      end
    end
  end

  test "with both limits :infinity nothing is refused" do
    lua = with_sequence(Lua.new(max_shared_function_words: :infinity, max_function_terms: :infinity))

    lua =
      Lua.set!(lua, [:identity], fn [x] -> [x] end)

    assert eval!(lua, "local f = identity for i = 1, 12 do f = sequence({f, f}) end return f(1)") == [1]
  end

  test "wrapping the same Elixir function twice gives one Lua value" do
    f = fn args -> args end
    {first, lua} = Lua.encode!(Lua.new(), f)
    {second, _lua} = Lua.encode!(lua, f)

    assert Display.unwrap(first) == Display.unwrap(second)
  end
end
