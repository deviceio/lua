defmodule Lua.VM.TableBorderTest do
  @moduledoc """
  Pins the cached sequence border on `%Lua.VM.Table{}`: the common no-hole
  `#t` must be O(1) (an integer `border`), while every mutation that could
  invalidate it falls back to a scan that still returns a valid Lua 5.3
  §6.1 border (for a table with holes, `#t` may be any valid border).
  """

  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Lua.VM.Table

  defp build(pairs), do: Enum.reduce(pairs, %Table{}, fn {k, v}, t -> Table.put(t, k, v) end)
  defp seq(n), do: build(Enum.map(1..n, &{&1, &1}))

  # A single mutation: a key drawn from a small range (so dense runs, holes,
  # and contiguous refills interleave heavily — the shape the stale-border
  # bug lived in) paired with either a value or the :delete sentinel.
  defp op_gen do
    key =
      frequency([
        {8, integer(1..10)},
        {1, integer(-2..0)},
        {1, string(?a..?z, min_length: 1, max_length: 2)}
      ])

    value = frequency([{3, integer(1..1000)}, {1, constant(:delete)}])

    tuple({key, value})
  end

  defp apply_op(t, k, :delete), do: Table.put(t, k, nil)
  defp apply_op(t, k, v), do: Table.put(t, k, v)

  # `present` tracks only positive-integer keys mapped to a non-nil value —
  # the only keys that bear on the sequence border.
  defp track(present, k, :delete) when is_integer(k) and k >= 1, do: MapSet.delete(present, k)
  defp track(present, k, _v) when is_integer(k) and k >= 1, do: MapSet.put(present, k)
  defp track(present, _k, _v), do: present

  # `b` is a legal Lua 5.3 §6.1 border for the live key set `present` iff
  # t[b] is non-nil (or b == 0) and t[b + 1] is nil. A holey table has more
  # than one legal border, so this checks the boundary condition, not a value.
  defp legal_border?(present, b) do
    (b == 0 or MapSet.member?(present, b)) and not MapSet.member?(present, b + 1)
  end

  test "empty table has length 0 and an integer border" do
    t = %Table{}
    assert Table.length(t) == 0
    assert t.border == 0
  end

  test "contiguous appends give length n with an integer border (O(1) arm)" do
    t = seq(5)
    assert Table.length(t) == 5
    assert t.border == 5
  end

  test "appending one past the border extends the cached border" do
    t = seq(3)
    t = Table.put(t, 4, 4)
    assert t.border == 4
    assert Table.length(t) == 4
  end

  test "popping the tail leaves a valid length" do
    t = seq(5)
    t = Table.put(t, 5, nil)
    # Clearing the tail (key == cached border) lowers the cached border by one,
    # so that a pop and the `#t` after it take the same time at any length.
    assert t.border == 4
    assert Table.length(t) == 4
  end

  test "an in-array delete lowers the cached border to just under the hole" do
    # A delete at or below the border leaves a hole there, and everything under
    # the hole is still dense.
    t = seq(5)
    assert t.border == 5

    t = Table.put(t, 5, nil)
    assert t.border == 4
    assert Table.length(t) == 4

    # Legal borders are 1 and 4.
    t = seq(4)
    t = Table.put(t, 2, nil)
    assert t.border == 1
    assert legal_border?(MapSet.new([1, 3, 4]), Table.length(t))

    # A hole above the border changes nothing.
    t = Table.put(t, 4, nil)
    assert t.border == 1
  end

  test "a push after a pop raises the cached border again" do
    t = 5 |> seq() |> Table.put(5, nil) |> Table.put(5, :again)
    assert t.border == 5
    t = t |> Table.put(5, nil) |> Table.put(4, nil) |> Table.put(4, :again)
    assert t.border == 4
  end

  test "filling a hole between two runs leaves the border to a scan" do
    t = 5 |> seq() |> Table.put(3, nil) |> Table.put(3, :again)
    assert t.border == :dirty
    assert Table.length(t) == 5
  end

  test "the cached border is right after every short sequence of writes" do
    # All sequences of six writes and deletes on keys 1..4.
    ops = for k <- 1..4, v <- [:v, nil], do: {k, v}

    Enum.reduce(1..6, [{%Table{}, MapSet.new()}], fn _, tables ->
      for {t, present} <- tables, {k, v} <- ops do
        t = Table.put(t, k, v)
        present = if v, do: MapSet.put(present, k), else: MapSet.delete(present, k)
        # What a scan from 1 finds.
        first_hole = Enum.find(1..5, &(&1 not in present))
        if Table.length(t) != first_hole - 1, do: flunk("#{inspect(t)}: #{Table.length(t)}")
        {t, present}
      end
    end)
  end

  test "the cached border is right after a collection takes entries out of a weak table" do
    # Every set of entries removed from 1..6, out of a table that was filled in
    # order, one that was popped and pushed, and one with keys parked in the hash.
    popped = build([{1, 1}, {2, 2}, {3, 3}, {3, nil}, {3, 3}, {4, 4}, {5, 5}, {6, 6}])
    tables = [seq(6), popped, build([{1, 1}, {2, 2}, {4, 4}, {6, 6}])]
    first_hole = fn t -> Enum.find(1..9, &(Table.get(t, &1) == nil)) end

    for t <- tables, bits <- 0..63 do
      gone? = &(Bitwise.band(bits, Bitwise.bsl(1, &1 - 1)) != 0)
      t = Table.drop_weak(t, fn key, _value -> gone?.(key) end, fn _key -> false end)
      assert Table.length(t) == first_hole.(t) - 1

      # Then a push, and one more: into the hole, and up to the next run.
      t = Table.put(t, Table.length(t) + 1, :pushed)
      assert Table.length(t) == first_hole.(t) - 1
      t = Table.put(t, Table.length(t) + 1, :pushed)
      assert Table.length(t) == first_hole.(t) - 1
    end
  end

  test "repeated tail pop stays correct down to empty" do
    t = seq(4)

    t = Table.put(t, 4, nil)
    assert Table.length(t) == 3

    t = Table.put(t, 3, nil)
    assert Table.length(t) == 2

    t = Table.put(t, 2, nil)
    assert Table.length(t) == 1

    t = Table.put(t, 1, nil)
    assert Table.length(t) == 0
  end

  test "hole strictly beyond the cached border keeps the border valid" do
    t = seq(3)
    assert t.border == 3

    # t[5] routes to the hash (sparse beyond border) and dirties the cache,
    # because a later contiguous fill could promote it.
    t = Table.put(t, 5, 5)
    assert t.border == :dirty
    assert Table.length(t) == 3

    # Removing the sparse key leaves a valid length.
    t = Table.put(t, 5, nil)
    assert Table.length(t) == 3
    assert Table.get(t, 5) == nil
  end

  test "in-border overwrite keeps the cached border" do
    t = seq(5)
    t = Table.put(t, 2, :two)
    assert t.border == 5
    assert Table.length(t) == 5
    assert Table.get(t, 2) == :two
  end

  test "holey table reports a legal border and keeps every live key readable" do
    t = seq(5)
    t = Table.put(t, 3, nil)

    # A table with a hole at 3 has valid borders 2 and 5; #t may be either.
    assert Table.length(t) in [2, 5]

    assert Table.get(t, 1) == 1
    assert Table.get(t, 2) == 2
    assert Table.get(t, 3) == nil
    assert Table.get(t, 4) == 4
    assert Table.get(t, 5) == 5
  end

  test "float keys behave like their integer slots" do
    t = build([{1.0, :a}, {2.0, :b}, {3, :c}])
    assert Table.length(t) == 3
    assert t.border == 3

    t = Table.put(t, 3.0, nil)
    assert Table.length(t) == 2
  end

  test "string-field write does not dirty the border" do
    t = seq(3)
    t = Table.put(t, "x", 1)
    assert t.border == 3
    assert Table.length(t) == 3
  end

  test "deleting a string key does not dirty the border" do
    t = seq(3)
    t = Table.put(t, "x", 1)
    t = Table.put(t, "x", nil)
    assert t.border == 3
    assert Table.length(t) == 3
  end

  test "non-positive integer-key write does not dirty the border" do
    # Keys <= 0 never bear on the sequence border, so they route through the
    # hash without invalidating the cached integer (border stays O(1)).
    t = seq(3)

    t = Table.put(t, 0, :zero)
    assert t.border == 3
    assert Table.length(t) == 3

    t = Table.put(t, -5, :neg)
    assert t.border == 3
    assert Table.length(t) == 3
  end

  test "deleting a non-positive integer key does not dirty the border" do
    t = seq(3)
    t = Table.put(t, 0, :zero)
    t = Table.put(t, 0, nil)
    assert t.border == 3
    assert Table.length(t) == 3
  end

  test "appending after an in-border overwrite extends the cached border" do
    t = seq(3)
    t = Table.put(t, 2, :two)
    assert t.border == 3

    t = Table.put(t, 4, 4)
    assert t.border == 4
    assert Table.length(t) == 4
  end

  test "sparse fill promotes parked keys and updates the border" do
    t = seq(2)
    t = Table.put(t, 4, 4)
    assert t.border == :dirty
    assert Table.length(t) == 2

    # Filling the gap at 3 promotes both 3 and the parked 4 into the array.
    t = Table.put(t, 3, 3)
    assert t.border == 4
    assert Table.length(t) == 4
  end

  test "1000-element append loop stays linear and reports the right length" do
    t = Enum.reduce(1..1000, %Table{}, fn i, acc -> Table.put(acc, i, i) end)
    assert t.border == 1000
    assert Table.length(t) == 1000
  end

  test "appending past a leading hole does not resurrect a stale border" do
    # delete leaves a hole inside the array region while keeping arr_n as the
    # high-water mark. A later append at arr_n + 1 must NOT cache arr_n as the
    # border: slot 1 is still a hole, so the only borders are 0 and the new top.
    t = seq(5)
    t = Table.put(t, 1, nil)
    assert Table.length(t) == 0

    t = Table.put(t, 6, 60)
    # 1..5 still has the hole at 1, so the contiguous-from-1 border is 0.
    assert Table.length(t) == 0
    refute t.border == 6
  end

  test "appending past an interior hole keeps length at the hole" do
    t = seq(5)
    t = Table.put(t, 3, nil)
    t = Table.put(t, 6, 60)
    # Hole at 3: contiguous-from-1 border is 2 (1,2 then gap).
    assert Table.length(t) == 2
    refute t.border == 6
  end

  test "from_data over an out-of-order map reports a legal integer border" do
    # A literal map iterates in an arbitrary order; from_data folds put/3 over
    # it starting from border 0. When key 2 lands before key 1, the write at 2
    # cannot take the O(1) contiguous-append arm — it parks in the hash and
    # dirties the border, and the later fill at 1 must absorb-scan to a valid
    # border rather than caching a stale integer.
    t = Table.from_data(%{2 => :b, 1 => :a, 3 => :c})

    assert Table.length(t) == 3
    assert legal_border?(MapSet.new([1, 2, 3]), Table.length(t))
    assert Table.get(t, 1) == :a
    assert Table.get(t, 2) == :b
    assert Table.get(t, 3) == :c
  end

  test "from_data over a holey map reports a legal border, not a stale top" do
    t = Table.from_data(%{1 => :a, 2 => :b, 4 => :d})

    # Hole at 3: legal borders are 2 and 4; #t must be one of them, never a
    # stale value that skips the gap.
    assert Table.length(t) in [2, 4]
    assert legal_border?(MapSet.new([1, 2, 4]), Table.length(t))
    assert Table.get(t, 4) == :d
  end

  test "replace_data over a dense table with an interior hole re-splits to a legal border" do
    # Seed the border integer cache via a dense append run, then replace the
    # contents wholesale with a map that has an interior hole. replace_data
    # seeds border: :dirty before re-splitting, so the result must reflect the
    # new key set, not the prior dense cache.
    t = Table.replace_data(seq(5), %{1 => :a, 2 => :b, 4 => :d})

    assert Table.length(t) in [2, 4]
    assert legal_border?(MapSet.new([1, 2, 4]), Table.length(t))
    assert Table.get(t, 1) == :a
    assert Table.get(t, 4) == :d
    # No resurrected key from the replaced dense table.
    assert Table.get(t, 3) == nil
    assert Table.get(t, 5) == nil
  end

  test "put_many full reorder of a dense table keeps the length" do
    # table.sort's fast path writes the sorted slice back via put_many, folding
    # put/3 through the in-border-overwrite arm (which flips border to :dirty).
    # A full reorder must leave length unchanged at 5.
    t = Table.put_many(seq(5), [{1, 50}, {2, 40}, {3, 30}, {4, 20}, {5, 10}])

    assert Table.length(t) == 5
    assert legal_border?(MapSet.new([1, 2, 3, 4, 5]), Table.length(t))
    assert Table.get(t, 1) == 50
    assert Table.get(t, 5) == 10
  end

  test "a positive-int hash insert dirties the border and drops the order memo together" do
    # arr_n is 3; a sparse insert at 10 routes through insert_hash, which sits
    # one line apart from the order memo invalidation. Both caches must drop:
    # the border because a later contiguous fill could promote 10 into #t, and
    # the memo because order_tail just grew a new hash key.
    t = 3 |> seq() |> Table.put("x", 1) |> Table.flush_order()
    assert is_integer(t.border)
    assert t.order_index

    t = Table.put(t, 10, 10)
    assert t.border == :dirty
    assert t.order_index == nil
    assert t.order_arr == nil
    assert Table.length(t) == 3
  end

  test "an in-array delete lowers the border but leaves the order memo intact" do
    # Array keys never live in `order`, so clearing an in-array slot must lower
    # the border (the dense run from 1 can only shrink) without touching the
    # hash iteration memo built by flush_order/1.
    t = 3 |> seq() |> Table.put("x", 1) |> Table.flush_order()
    index = t.order_index
    arr = t.order_arr
    assert index

    t = Table.put(t, 2, nil)
    assert t.border == 1
    assert t.order_index == index
    assert t.order_arr == arr
    assert legal_border?(MapSet.new([1, 3]), Table.length(t))
  end

  test "a string-key write drops the order memo but keeps the integer border" do
    # A non-positive-integer hash key never bears on #t, so the cached integer
    # border survives untouched while the order memo drops (order_tail grew).
    t = 3 |> seq() |> Table.put("x", 1) |> Table.flush_order()
    assert t.border == 3
    assert t.order_index

    t = Table.put(t, "y", 2)
    assert t.border == 3
    assert t.order_index == nil
    assert t.order_arr == nil
    assert Table.length(t) == 3
  end

  test "absorb promoting a parked key out of the hash drops the order memo" do
    # Park key 4 in the hash (sparse beyond arr_n == 2), flush_order to build
    # the iteration memo, then fill the gap at 3. The put at 3 absorbs both 3
    # and the parked 4 into the array via absorb_from_hash, which calls
    # drop_hash_key to evict 4 from `order`. The order memo must be dropped
    # (not left stale, surfacing 4 as a phantom hash entry), and a fresh
    # integer border must be re-established.
    t = 2 |> seq() |> Table.put(4, 4) |> Table.flush_order()
    assert t.order_index
    assert t.order_arr

    t = Table.put(t, 3, 3)
    assert t.border == 4
    assert t.order_index == nil
    assert t.order_arr == nil
    assert Table.length(t) == 4

    # pairs() must yield 1..4 from the array exactly once, with no stale hash
    # entry resurrecting the now-promoted key 4.
    assert iter_keys(t) == [1, 2, 3, 4]
  end

  # Walk the table the way pairs() does — `next_entry/2` from nil, threading the
  # previous key — and collect the keys in iteration order.
  defp iter_keys(table) do
    nil
    |> Stream.unfold(fn key ->
      case Table.next_entry(table, key) do
        nil -> nil
        {k, _v} -> {k, k}
      end
    end)
    |> Enum.to_list()
  end

  # Every way the array and the hash are written, checked after each step
  # against a scan from 1.
  defp table_op do
    key =
      frequency([
        {8, integer(1..12)},
        {1, integer(-2..0)},
        {1, member_of(["a", "b", 1.5, 2.0, 40])}
      ])

    frequency([
      {6, tuple({constant(:put), key, frequency([{2, constant(:v)}, {1, constant(nil)}])})},
      {3, constant(:push)},
      {3, constant(:pop)},
      {1, tuple({constant(:insert), integer(1..12)})},
      {1, tuple({constant(:remove), integer(1..12)})},
      {1, tuple({constant(:put_many), list_of(tuple({integer(1..12), member_of([:v, nil])}), max_length: 6)})},
      # Its one caller, table.sort, writes back values it read below the length,
      # so there is no nil among them.
      {1, tuple({constant(:replace_sequence), list_of(constant(:sorted), max_length: 8)})},
      {1, tuple({constant(:replace_data), list_of(integer(1..12), max_length: 8)})},
      {1, tuple({constant(:drop_weak), list_of(integer(1..12), max_length: 6)})},
      {1, constant(:flush_order)}
    ])
  end

  defp run_op(t, {:put, k, v}), do: Table.put(t, k, v)
  defp run_op(t, :push), do: Table.put(t, Table.length(t) + 1, :v)

  defp run_op(t, :pop) do
    case Table.length(t) do
      0 -> t
      n -> Table.put(t, n, nil)
    end
  end

  # The writes `table.insert` and `table.remove` make: shift one at a time.
  defp run_op(t, {:insert, pos}) do
    n = Table.length(t)
    pos = min(pos, n + 1)
    t = Enum.reduce(n..pos//-1, t, &Table.put(&2, &1 + 1, Table.get(&2, &1)))
    Table.put(t, pos, :v)
  end

  defp run_op(t, {:remove, pos}) do
    case Table.length(t) do
      n when pos <= n ->
        t = Enum.reduce(pos..(n - 1)//1, t, &Table.put(&2, &1, Table.get(&2, &1 + 1)))
        Table.put(t, n, nil)

      _ ->
        t
    end
  end

  defp run_op(t, {:put_many, pairs}), do: Table.put_many(t, pairs)
  defp run_op(t, {:replace_sequence, values}), do: Table.replace_sequence(t, values)
  defp run_op(t, {:replace_data, keys}), do: Table.replace_data(t, Map.new(keys, &{&1, :v}))
  defp run_op(t, {:drop_weak, keys}), do: Table.drop_weak(t, fn k, _v -> k in keys end, fn _k -> false end)
  defp run_op(t, :flush_order), do: Table.flush_order(t)

  defp scanned_length(t, n) do
    if Table.get(t, n + 1) == nil, do: n, else: scanned_length(t, n + 1)
  end

  property "the cached length equals a scan from 1 after every kind of write" do
    check all(ops <- list_of(table_op(), max_length: 60), max_runs: 2000) do
      Enum.reduce(ops, %Table{}, fn op, t ->
        t = run_op(t, op)
        assert Table.length(t) == scanned_length(t, 0)
        assert Table.entry_count(t) == length(Table.pairs(t))
        t
      end)
    end
  end

  property "`#t` in a script equals a scan after inserts, removes and nil writes" do
    stmt =
      one_of([
        map(integer(1..10), &"t[#{&1}] = 1"),
        map(integer(1..10), &"t[#{&1}] = nil"),
        map(integer(1..10), &"rawset(t, #{&1}, 1)"),
        map(integer(1..10), &"rawset(t, #{&1}, nil)"),
        constant("t[#t + 1] = 1"),
        constant("table.insert(t, 1)"),
        constant("table.insert(t, 1, 1)"),
        constant("table.remove(t)"),
        constant("if #t > 0 then table.remove(t, 1) end"),
        constant("table.sort(t, function(a, b) return (a or 0) < (b or 0) end)")
      ])

    check all(stmts <- list_of(stmt, max_length: 30), max_runs: 300) do
      body = Enum.map_join(stmts, "\n", &("do " <> &1 <> " end check()"))

      code = """
      local t = {}
      local function check()
        local n = 0
        while rawget(t, n + 1) ~= nil do n = n + 1 end
        assert(#t == n, "#t is " .. #t .. ", a scan finds " .. n)
      end
      #{body}
      """

      # table.sort refuses a sequence with holes in some orders; that is not
      # what this property is about.
      try do
        Lua.eval!(code)
      rescue
        e in Lua.RuntimeException ->
          if Exception.message(e) =~ "#t is", do: reraise(e, __STACKTRACE__)
      end
    end
  end

  describe "Lua-level #t through the table stdlib" do
    test "table.insert append loop reports the loop count" do
      assert {[100], _} =
               Lua.eval!("""
               local t = {}
               for i = 1, 100 do table.insert(t, i) end
               return #t
               """)
    end

    test "mid-sequence table.insert(t, pos, v) grows the length by one" do
      assert {[101], _} =
               Lua.eval!("""
               local t = {}
               for i = 1, 100 do table.insert(t, i) end
               table.insert(t, 50, 999)
               return #t
               """)
    end

    test "table.remove of the tail and at a position each shrink the length by one" do
      assert {[99], _} =
               Lua.eval!("""
               local t = {}
               for i = 1, 100 do table.insert(t, i) end
               table.remove(t)
               return #t
               """)

      assert {[99], _} =
               Lua.eval!("""
               local t = {}
               for i = 1, 100 do table.insert(t, i) end
               table.remove(t, 50)
               return #t
               """)
    end

    test "a full collection that empties slots of a weak table shortens it, and a push goes to the hole" do
      for kept <- [[], [1], [1, 2], [1, 2, 4], [2, 3, 5], [1, 2, 3, 4, 5]] do
        lua = Lua.set!(Lua.new(gc: :auto), [:kept], kept)

        {_, lua} =
          Lua.eval!(lua, """
          t, held = setmetatable({}, {__mode = "v"}), {}
          for i = 1, 5 do t[#t + 1] = {i} end
          for _, i in ipairs(kept) do held[i] = t[i] end
          """)

        {_, lua} = Lua.eval!(lua, "return 0")
        lua = Lua.gc(lua, mode: :major)
        hole = Enum.find(1..6, &(&1 not in kept))

        assert {[n, nil, "pushed", true], _} =
                 Lua.eval!(lua, """
                 local n = #t
                 local before = t[n + 1]
                 t[n + 1] = "pushed"
                 return n, before, t[n + 1], t[#t] ~= nil and t[#t + 1] == nil
                 """)

        assert n == hole - 1
      end
    end

    test "table.sort leaves the length unchanged" do
      assert {[100, 1, 100], _} =
               Lua.eval!("""
               local t = {}
               for i = 1, 100 do table.insert(t, 101 - i) end
               table.sort(t)
               return #t, t[1], t[100]
               """)
    end
  end

  property "length/1 returns a legal border after every mutation" do
    check all(ops <- list_of(op_gen(), max_length: 60)) do
      Enum.reduce(ops, {%Table{}, MapSet.new()}, fn {k, v}, {t, present} ->
        t = apply_op(t, k, v)
        present = track(present, k, v)
        len = Table.length(t)

        assert is_integer(len) and len >= 0

        assert legal_border?(present, len),
               "length=#{len} is not a legal border for live keys " <>
                 "#{inspect(Enum.sort(present))} after op #{inspect({k, v})} " <>
                 "(border field=#{inspect(t.border)})"

        {t, present}
      end)
    end
  end

  property "get/2 stays consistent with an independent key=>value oracle" do
    check all(ops <- list_of(op_gen(), max_length: 60)) do
      {table, oracle} =
        Enum.reduce(ops, {%Table{}, %{}}, fn {k, v}, {t, oracle} ->
          oracle = if v == :delete, do: Map.delete(oracle, k), else: Map.put(oracle, k, v)
          {apply_op(t, k, v), oracle}
        end)

      for k <- ops |> Enum.map(&elem(&1, 0)) |> Enum.uniq() do
        assert Table.get(table, k) == Map.get(oracle, k)
      end
    end
  end
end
