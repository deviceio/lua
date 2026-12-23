defmodule Lua.VM.GCPropertyTest do
  @moduledoc """
  Random programs run twice, once without any collection and once with collections
  at arbitrary points, and have to agree on every result and on every object that
  is still reachable. `Lua.GCCheck` checks each explicit collection on its own as
  well. Half of the programs also run the second state with `gc: :auto`, so that
  it collects by itself whenever a call hands it back.

  The short run is part of `mix test`. The long one is not:

      mix test --only gc_long test/lua/vm/gc_property_test.exs

  `GC_RUNS` sets the number of programs in the long run.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Lua.GCCheck

  @runs 100
  @long_runs String.to_integer(System.get_env("GC_RUNS", "10000"))

  @prelude """
  a, b, c, d = {}, {}, {}, {}
  log = {}
  function note(x) log[#log + 1] = type(x) == "table" and (rawget(x, "v") or "table") or tostring(x) end
  """

  # -- programs ------------------------------------------------------------
  defp slot, do: member_of(~w(a b c d))
  defp num, do: integer(0..99)
  defp key, do: one_of([map(member_of(~w(k m n)), &".#{&1}"), map(integer(1..4), &"[#{&1}]")])

  defp stmt do
    frequency([
      {4, gen(all(x <- slot(), k <- key(), n <- num(), do: "rawset_ok = pcall(function() #{x}#{k} = {v = #{n}} end)"))},
      {4, gen(all(x <- slot(), k <- key(), n <- num(), do: "if not getmetatable(#{x}) then #{x}#{k} = {v = #{n}} end"))},
      {3, gen(all(x <- slot(), y <- slot(), k <- key(), do: "rawset(#{x}, '#{String.replace(k, ~r/\W/, "")}', #{y})"))},
      {2, gen(all(x <- slot(), y <- slot(), n <- num(), do: "rawset(#{x}, #{y}, {v = #{n}})"))},
      {3, gen(all(x <- slot(), k <- key(), do: "pcall(function() #{x}#{k} = nil end)"))},
      {2, gen(all(x <- slot(), do: "#{x} = {}"))},
      {1, gen(all(x <- slot(), y <- slot(), do: "#{x} = #{y}"))},
      {2, gen(all(x <- slot(), n <- num(), do: "setmetatable(#{x}, {__index = {z = {v = #{n}}}}) note(#{x}.z)"))},
      {2,
       gen(
         all(
           x <- slot(),
           n <- num(),
           do: "local t = {} setmetatable(#{x}, {__newindex = t, sink = t}) #{x}.fresh = {v = #{n}}"
         )
       )},
      {1, gen(all(x <- slot(), do: "setmetatable(#{x}, nil)"))},
      {2, gen(all(x <- slot(), n <- num(), do: "table.insert(#{x}, {v = #{n}})"))},
      {1, gen(all(x <- slot(), do: "if #(#{x}) > 0 then note(table.remove(#{x})) end"))},
      {2,
       gen(
         all(
           x <- slot(),
           n <- num(),
           do:
             "local s = {} for i = 1, 5 do s[i] = {v = (i * #{n}) % 7} end rawset(#{x}, 's', s) table.sort(s, function(p, q) return p.v < q.v end) note(s[1])"
         )
       )},
      {2,
       gen(
         all(
           x <- slot(),
           n <- num(),
           do:
             "if rawget(#{x}, 's') then local s = #{x}.s for i = 1, #s do s[i] = {v = (i + #{n}) % 5} end table.sort(s, function(p, q) return p.v < q.v end) end"
         )
       )},
      {3,
       gen(
         all(
           x <- slot(),
           n <- num(),
           do: "do local u = {v = #{n}} rawset(#{x}, 'f', function(z) if z then u = z end return u end) end"
         )
       )},
      {3, gen(all(x <- slot(), n <- num(), do: "if rawget(#{x}, 'f') then #{x}.f({v = #{n}}) end"))},
      {2, gen(all(x <- slot(), do: "if rawget(#{x}, 'f') then note(#{x}.f()) end"))},
      {1, gen(all(x <- slot(), n <- num(), do: "if rawget(#{x}, 'f') then debug.setupvalue(#{x}.f, 1, {v = #{n}}) end"))},
      {2,
       gen(
         all(
           x <- slot(),
           n <- num(),
           do:
             "local w = {v = #{n}} pcall(function() rawset(#{x}, 'e', w) rawset(#{x}, 'g', function() return w end) error({w}) end) note(#{x}.g())"
         )
       )},
      {2, gen(all(x <- slot(), do: "rawset(#{x}, 'it', string.gmatch('p q r s', '%a'))"))},
      {2, gen(all(x <- slot(), do: "if rawget(#{x}, 'it') then note(#{x}.it()) end"))},
      {1,
       gen(
         all(
           x <- slot(),
           do: "local n = 0 for k, v in pairs(#{x}) do n = n + 1 if n % 2 == 0 then rawset(#{x}, k, nil) end end note(n)"
         )
       )},
      {1, gen(all(x <- slot(), do: "local k = next(#{x}) note(k == nil)"))},
      {2,
       gen(all(n <- integer(1..30), do: "for i = 1, #{n} do local t = {i, {i}} local f = function() return t end end"))},
      {2,
       gen(
         all(
           x <- slot(),
           n <- num(),
           do:
             "function handler() rawset(#{x}, 'h', {v = #{n}}) local t = {} for i = 1, 5 do t[i] = {v = i} end return t[3] end note(serve())"
         )
       )},
      {2,
       gen(
         all(
           x <- slot(),
           n <- num(),
           do:
             "local mine = {v = #{n}} local ok = pcall(function() rawset(#{x}, 'q', {v = #{n}}) serve() error('x') end) note(mine) note(rawget(#{x}, 'q'))"
         )
       )},
      {1,
       gen(
         all(
           x <- slot(),
           n <- num(),
           do:
             "local env = {o = #{x}, rawset = rawset} load('rawset(o, \"l\", {v = #{n}})', 'c', 't', env)() note(#{x}.l)"
         )
       )},
      {1, gen(all(x <- slot(), do: "rawset(#{x}, 'ud', mkud(#{x}))"))},
      # userdata that is the only owner of a table, plain and inside a struct
      {1, gen(all(x <- slot(), n <- num(), do: "rawset(#{x}, 'ud', mkud({v = #{n}}))"))},
      # userdata held only by a suspended local while other native calls run
      {1, gen(all(n <- num(), do: "local u = mkud({v = #{n}}) tostring(1) serve() note(unud(u))"))},
      # a host that throws the call away and returns the state it was given,
      # while the script holds a table and a closure of its own
      {3,
       gen(
         all(
           x <- slot(),
           n <- num(),
           do:
             "local mine = {v = #{n}} local function bump() mine.v = mine.v + 1 return mine.v end note(discard()) note(bump()) rawset(#{x}, 'm', mine)"
         )
       )},
      {1,
       gen(
         all(
           x <- slot(),
           n <- num(),
           do:
             "local parts = {} for i = 1, 3 do parts[i] = {v = i + #{n}} discard() end note(parts[1]) rawset(#{x}, 'p', parts)"
         )
       )},
      # a host that keeps a table in private storage and hands it back later
      {2, gen(all(n <- num(), do: "keep_it({v = #{n}, inner = {v = #{n}}})"))},
      {2, gen(all(x <- slot(), do: "local t = give() if t then note(t.inner) rawset(#{x}, 'given', t) end"))},
      # a host that calls a Lua function it was handed, collecting when it returns
      {2,
       gen(
         all(
           x <- slot(),
           n <- num(),
           do:
             "local seen = {v = #{n}} local r = callit(function() rawset(#{x}, 'c', {v = seen.v}) return {v = seen.v + 1} end) note(r) note(seen)"
         )
       )},
      # a collection asked for while Lua is running must be refused
      {1, constant("local keep = {v = 1} pcall(try_gc) note(keep)")},
      {1, gen(all(x <- slot(), do: "if rawget(#{x}, 'ud') then local t = unud(#{x}.ud) note(t) end"))}
    ])
  end

  defp op do
    frequency([
      {6,
       map(list_of(stmt(), min_length: 1, max_length: 5), &{:eval, Enum.map_join(&1, "\n", fn s -> "do #{s} end" end)})},
      {1,
       map(list_of(stmt(), min_length: 1, max_length: 3), &{:fail, Enum.map_join(&1, "\n", fn s -> "do #{s} end" end)})},
      {1, gen(all(x <- slot(), n <- num(), do: {:set, x, n}))},
      {1, gen(all(x <- slot(), do: {:hold, x}))},
      {1, constant(:put_private)},
      # go on from an older copy of the state after newer ones have been collected
      {1, constant(:save)},
      {1, constant(:restore)}
    ])
  end

  # -- running the same program with and without collection -----------------
  # `stress?` also collects inside every native call. Doing that so often leaves the write
  # barrier's remembered set mostly empty, so programs run both with and without it.
  #
  # `pacing` is `:manual`, or the thresholds of a state that collects by itself.
  defp fresh(collect?, stress?, pacing) do
    options =
      case pacing do
        {minor_after, major_pause} when collect? -> [gc: :auto, gc_minor_after: minor_after, gc_major_pause: major_pause]
        _ -> []
      end

    reentering = fn lua, call -> if collect?, do: GCCheck.collect_inside(lua, call), else: call.(lua) end

    call = fn function ->
      fn lua ->
        {:ok, results, lua} = Lua.call_function(lua, function, [])
        {results, lua}
      end
    end

    callbacks = %{
      serve: fn _args, lua -> reentering.(lua, call.([:handler])) end,
      discard: fn _args, lua ->
        reentering.(lua, fn inner ->
          {results, _thrown_away} = call.([:doomed]).(inner)
          {results, inner}
        end)
      end,
      callit: fn [function], lua -> reentering.(lua, call.(function)) end,
      keep_it: fn [value], lua -> {[], Lua.put_private(lua, :kept, value)} end,
      give: fn _args, lua ->
        case Lua.get_private(lua, :kept) do
          {:ok, value} -> {[value], lua}
          :error -> {[nil], lua}
        end
      end,
      mkud: fn [value], lua ->
        {userdata, lua} = Lua.encode!(lua, {:userdata, %URI{host: value}})
        {[userdata], lua}
      end,
      unud: fn [{:udref, id}], lua ->
        %URI{host: value} = lua.state.userdata[id]
        {[value], lua}
      end,
      try_gc: fn _args, lua ->
        Lua.gc(lua, mode: :major)
        exit(:collected_while_lua_was_running)
      end
    }

    lua =
      Enum.reduce(callbacks, Lua.new([sandboxed: []] ++ options), fn {name, function}, lua ->
        Lua.set!(lua, [name], function)
      end)

    {_, lua} =
      Lua.eval!(
        lua,
        """
        function handler() return {v = 0} end
        -- returns a number only: whatever else it makes is thrown away with the state
        function doomed() local t = {} for i = 1, 5 do t[i] = {v = i} end rawset(a, "doomed", t) return #t end
        """ <> @prelude
      )

    if stress?, do: GCCheck.stress_natives(lua), else: lua
  end

  defp step(nil, lua, held), do: {:ok, lua, held}

  defp step({:eval, src}, lua, held) do
    {r, lua} = Lua.eval!(lua, src <> "\nreturn #log, log[#log]")
    {{:ok, r}, lua, held}
  rescue
    e in Lua.RuntimeException -> {{:raised, Exception.message(e)}, lua, held}
  end

  defp step({:fail, src}, lua, held) do
    {_, lua} = Lua.eval!(lua, "function boom()\n#{src}\nerror('boom') end")
    {:error, e, lua} = Lua.call_function(lua, [:boom], [])
    {{:error, Exception.message(e)}, lua, held}
  end

  defp step({:set, x, n}, lua, held),
    do: {:ok, Lua.set!(lua, [String.to_atom(x)], %{"v" => n, "in" => [%{"v" => n}]}), held}

  defp step({:hold, x}, lua, _held), do: {:ok, lua, [lua |> Lua.get!([String.to_atom(x)], decode: false) |> Lua.unwrap()]}

  defp step({:hold_private, x}, lua, held) do
    {:ok, lua, [ref]} = step({:hold, x}, lua, held)
    {:ok, Lua.put_private(lua, :held, ref), [ref]}
  end

  defp step(:put_private, lua, held) do
    {t, lua} = Lua.encode!(lua, %{"v" => 1})
    {:ok, Lua.put_private(lua, :p, t), held}
  end

  defp strip(m) when is_binary(m), do: Regex.replace(~r/0x[0-9a-f]+/, m, "0x")
  defp strip({k, m}), do: {k, strip(m)}
  defp strip(o), do: o

  # Report the first difference instead of printing two whole heaps.
  defp same_heap!(same, same), do: :ok
  defp same_heap!({r1, _}, {r2, _}) when r1 != r2, do: flunk("roots differ:\n#{inspect(r1)}\n#{inspect(r2)}")

  defp same_heap!({_, l1}, {_, l2}) do
    [{x, y} | _] = l1 |> Enum.zip(l2 ++ List.duplicate(:missing, length(l1))) |> Enum.reject(fn {x, y} -> x == y end)

    d =
      if match?({_, {_, {:map, _}}}, x) and match?({_, {_, {:map, _}}}, y),
        do:
          {elem(elem(elem(x, 1), 1), 1) -- elem(elem(elem(y, 1), 1), 1),
           elem(elem(elem(y, 1), 1), 1) -- elem(elem(elem(x, 1), 1), 1)},
        else: {x, y}

    flunk("heaps differ at #{inspect(elem(x, 0))}: #{inspect(d, limit: 40)}")
  end

  property "collecting anywhere never changes a program's results or its reachable heap" do
    check all(program <- program(14), stress? <- boolean(), pacing <- pacing(), max_runs: @runs) do
      compare(program, stress?, pacing)
    end
  end

  @tag :gc_long
  @tag timeout: :infinity
  property "the same, over many more and longer programs" do
    check all(
            program <- program(40),
            stress? <- boolean(),
            pacing <- pacing(),
            max_runs: @long_runs,
            max_generation_size: 60
          ) do
      compare(program, stress?, pacing)
    end
  end

  defp pacing do
    one_of([constant(:manual), tuple({integer(1..200), member_of([100, 150, 200])})])
  end

  defp program(max_length) do
    list_of({op(), member_of([:none, :minor, :minor, :major, :auto])}, min_length: 1, max_length: max_length)
  end

  defp compare(program, stress?, pacing) do
    start = {fresh(false, false, pacing), [], fresh(true, stress?, pacing), []}

    Enum.reduce(program, {start, start}, fn
      {:save, _}, {current, _saved} -> {current, current}
      {:restore, mode}, {_current, saved} -> {advance(saved, nil, mode), saved}
      {op, mode}, {current, saved} -> {advance(current, anchor(op, pacing), mode), saved}
    end)
  end

  # A state that collects by itself frees what only the host holds, so there a held
  # reference goes into private storage as well.
  defp anchor({:hold, x}, pacing) when pacing != :manual, do: {:hold_private, x}
  defp anchor(op, _pacing), do: op

  # Runs `op` on both states, then collects the second one as `mode` says.
  defp advance({plain, h1, coll, h2}, op, mode) do
    {o1, plain, h1} = step(op, plain, h1)
    {o2, coll, h2} = step(op, coll, h2)
    assert strip(o1) == strip(o2)
    GCCheck.invariant!(coll.state, h2)

    coll = collect(coll, h2, mode)
    same_heap!(GCCheck.canonical(plain.state, h1, __MODULE__), GCCheck.canonical(coll.state, h2, __MODULE__))
    {plain, h1, coll, h2}
  end

  defp collect(lua, _held, :none), do: lua

  defp collect(lua, held, mode) do
    # Without this `:auto` waits for 1,000 new objects, which these programs rarely make.
    lua = if mode == :auto, do: put_in(lua.state.gc.major_at, 1), else: lua
    collected = Lua.gc(lua, mode: mode, keep: held)
    GCCheck.collected!(lua.state, collected.state, held, mode)
    collected
  end
end
