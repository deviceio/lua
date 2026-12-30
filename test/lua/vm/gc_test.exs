defmodule Lua.VM.GCTest do
  @moduledoc """
  Pins `Lua.gc/2`: what each mode frees and keeps, that the write barrier
  covers every VM write path, how `:auto` paces itself, and what collecting
  from inside a callback frees.
  """

  use ExUnit.Case, async: true

  alias Lua.VM.GC
  alias Lua.VM.State

  @soak """
  local counter = 0
  function step()
    counter = counter + 1
    for i = 1, 100 do
      local scratch = {i, tostring(i), {nested = i}}
    end
    local response = {body = string.rep("x", 8192)}
    return counter
  end
  """

  defp heap_size(%Lua{state: state}) do
    {map_size(state.tables), map_size(state.upvalue_cells)}
  end

  # A minor collection can keep garbage, but it must not free a live object.
  defp assert_minor_keeps_live(lua) do
    minor = Lua.gc(lua, mode: :minor).state
    major = Lua.gc(lua, mode: :major).state

    assert Enum.reject(Map.keys(major.tables), &is_map_key(minor.tables, &1)) == []
    assert Enum.reject(Map.keys(major.upvalue_cells), &is_map_key(minor.upvalue_cells, &1)) == []
  end

  describe "major" do
    test "retained state returns to baseline after every call" do
      {_, lua} = Lua.eval!(Lua.new(), @soak)
      lua = Lua.gc(lua, mode: :major)
      baseline = heap_size(lua)

      lua =
        Enum.reduce(1..1_000, lua, fn n, lua ->
          {:ok, [^n], lua} = Lua.call_function(lua, [:step], [])
          Lua.gc(lua, mode: :major)
        end)

      assert heap_size(lua) == baseline
      assert {[1001], _} = Lua.eval!(lua, "return step()")
    end

    test "frees old garbage a minor collection keeps" do
      {_, lua} = Lua.eval!(Lua.new(), "big = {}")
      lua = Lua.gc(lua, mode: :major)
      {old, _} = heap_size(lua)
      {_, lua} = Lua.eval!(lua, "big = nil")

      assert {^old, _} = heap_size(Lua.gc(lua, mode: :minor))
      assert {freed, _} = heap_size(Lua.gc(lua, mode: :major))
      assert freed == old - 1
    end
  end

  test "without gc the same workload grows" do
    {_, lua} = Lua.eval!(Lua.new(), @soak)
    {before, _} = heap_size(lua)

    lua =
      Enum.reduce(1..10, lua, fn _, lua ->
        {:ok, _, lua} = Lua.call_function(lua, [:step], [])
        lua
      end)

    {after_calls, _} = heap_size(lua)
    assert after_calls - before >= 1_000
  end

  describe "minor" do
    test "frees young garbage and promotes survivors" do
      {_, lua} = Lua.eval!(Lua.new(), @soak)
      lua = Lua.gc(lua, mode: :major)
      baseline = heap_size(lua)

      {:ok, _, lua} = Lua.call_function(lua, [:step], [])
      lua = Lua.gc(lua, mode: :minor)

      assert heap_size(lua) == baseline
      assert lua.state.gc.young_from == lua.state.next_id
      assert lua.state.gc.remembered == %{}
    end

    # Each case writes a young table into an old table through a different VM write path.
    for {name, setup, write, read} <- [
          {"field write", "old = {}", "old.k = {v = 1}", "return old.k.v"},
          {"integer key write", "old = {}", "old[1] = {v = 1}", "return old[1].v"},
          {"computed key write", "old = {}", "local k = 'k' old[k] = {v = 1}", "return old.k.v"},
          {"write inside a function", "old = {}", "local function f() old.k = {v = 1} end f()", "return old.k.v"},
          {"write through a metatable without __newindex", "old = setmetatable({}, {})", "old.k = {v = 1}",
           "return old.k.v"},
          {"overwrite through a metatable", "old = setmetatable({k = 0}, {__newindex = error})", "old.k = {v = 1}",
           "return old.k.v"},
          {"__newindex table", "old = {} proxy = setmetatable({}, {__newindex = old})", "proxy.k = {v = 1}",
           "return old.k.v"},
          {"rawset", "old = {}", "rawset(old, 'k', {v = 1})", "return old.k.v"},
          {"table.insert", "old = {}", "table.insert(old, {v = 1})", "return old[1].v"},
          {"table.insert at position", "old = {0}", "table.insert(old, 1, {v = 1})", "return old[1].v"},
          {"table.move", "old = {}", "table.move({{v = 1}}, 1, 1, 1, old)", "return old[1].v"},
          {"table.sort", "old = {}",
           "old[1] = {v = 1} old[2] = {v = 0} table.sort(old, function(a, b) return a.v < b.v end)", "return old[2].v"},
          {"setmetatable", "old = {}", "setmetatable(old, {__index = {v = 1}})", "return old.v"},
          {"global write", "", "g = {v = 1}", "return g.v"},
          {"global write inside a function", "", "local function f() g = {v = 1} end f()", "return g.v"},
          {"closure stored in an old table", "old = {}", "local t = {v = 1} old.f = function() return t end",
           "return old.f().v"},
          {"old upvalue cell", "local c function set(x) c = x end function get() return c end", "set({v = 1})",
           "return get().v"}
        ] do
      test "keeps a young table reachable only through #{name}" do
        {_, lua} = Lua.eval!(Lua.new(sandboxed: []), unquote(setup))
        lua = Lua.gc(lua, mode: :major)
        {_, lua} = Lua.eval!(lua, unquote(write))

        assert_minor_keeps_live(lua)
        lua = Lua.gc(lua, mode: :minor)
        assert {[1], _} = Lua.eval!(lua, unquote(read))
      end
    end

    test "keeps a young table written through Lua.set!" do
      {_, lua} = Lua.eval!(Lua.new(), "old = {}")
      lua = Lua.gc(lua, mode: :major)
      lua = Lua.set!(lua, [:old, :k], %{"v" => 1})

      assert_minor_keeps_live(lua)
      lua = Lua.gc(lua, mode: :minor)
      assert {[1], _} = Lua.eval!(lua, "return old.k.v")
    end

    test "does no work for the numbers of objects already deleted" do
      lua = Lua.gc(Lua.new(), mode: :major)
      # Each pass of the outer loop makes an iterator that deletes its own cell.
      {_, lua} = Lua.eval!(lua, "for i = 1, 100000 do for _ in string.gmatch('a', 'a') do end end")
      assert lua.state.next_id - lua.state.gc.young_from >= 100_000

      {:reductions, before} = Process.info(self(), :reductions)
      lua = Lua.gc(lua, mode: :minor)
      {:reductions, done} = Process.info(self(), :reductions)

      assert done - before < 100_000
      assert lua.state.gc.young_from == lua.state.next_id
    end

    test "keeps the remembered set across a caught error" do
      {_, lua} = Lua.eval!(Lua.new(), "old = {} function boom() old.k = {v = 1} error('x') end")
      lua = Lua.gc(lua, mode: :major)
      {:error, _, lua} = Lua.call_function(lua, [:boom], [])

      assert_minor_keeps_live(lua)
      lua = Lua.gc(lua, mode: :minor)
      assert {[1], _} = Lua.eval!(lua, "return old.k.v")
    end
  end

  describe "auto" do
    test "first collection is major and sets the pacing threshold" do
      lua = Lua.gc(Lua.new())
      assert lua.state.gc.major_at > 0
      assert lua.state.gc.young_from == lua.state.next_id
    end

    test "does nothing until enough tables have been allocated" do
      lua = Lua.gc(Lua.new())
      {_, lua} = Lua.eval!(lua, "for i = 1, 10 do local t = {} end")
      assert Lua.gc(lua) == lua
    end

    test "keeps a long-running soak bounded" do
      {_, lua} = Lua.eval!(Lua.new(), @soak)
      lua = Lua.gc(lua)
      {baseline, _} = heap_size(lua)

      {lua, peak} =
        Enum.reduce(1..1_000, {lua, 0}, fn n, {lua, peak} ->
          {:ok, [^n], lua} = Lua.call_function(lua, [:step], [])
          lua = Lua.gc(lua)
          {tables, _} = heap_size(lua)
          {lua, max(peak, tables)}
        end)

      # Garbage accumulates only until the next minor collection.
      assert peak - baseline < 1_200
      assert {[1001], _} = Lua.eval!(lua, "return step()")
    end

    test "collects a workload that allocates closure cells but no tables" do
      {_, lua} =
        Lua.eval!(Lua.new(), """
        function step()
          local x = 0
          local f = function() return x end
          return f()
        end
        """)

      lua = Lua.gc(lua)
      {_, baseline} = heap_size(lua)

      lua =
        Enum.reduce(1..3_000, lua, fn _, lua ->
          {:ok, [0], lua} = Lua.call_function(lua, [:step], [])
          Lua.gc(lua)
        end)

      {_, cells} = heap_size(lua)
      assert cells - baseline < 1_100
    end

    test "collects a workload that allocates userdata but no tables" do
      lua =
        Lua.set!(Lua.new(), [:make], fn _args, lua ->
          {ud, lua} = Lua.encode!(lua, {:userdata, :payload})
          {[ud], lua}
        end)

      {_, lua} = Lua.eval!(lua, "function step() local u = make() end")
      lua = Lua.gc(lua)

      lua =
        Enum.reduce(1..5_000, lua, fn _, lua ->
          {:ok, _, lua} = Lua.call_function(lua, [:step], [])
          Lua.gc(lua)
        end)

      assert map_size(lua.state.userdata) < 3_000
    end
  end

  describe "auto pacing and userdata" do
    test "a minor collection frees young unreachable userdata" do
      {_, lua} = Lua.eval!(Lua.new(), "x = 1")
      lua = Lua.gc(lua, mode: :major)
      {_ud, lua} = Lua.encode!(lua, {:userdata, :garbage})
      {keep, lua} = Lua.encode!(lua, {:userdata, :kept})
      lua = Lua.set!(lua, [:holder], keep)
      assert map_size(lua.state.userdata) == 2

      lua = Lua.gc(lua, mode: :minor)
      assert map_size(lua.state.userdata) == 1
    end

    test "auto checks the major threshold even when few objects are young" do
      {_, lua} = Lua.eval!(Lua.new(), "keep = {} for i = 1, 50 do keep[i] = {} end")
      lua = Lua.gc(lua, mode: :major)
      assert lua.state.gc.major_at > 0
      lua = put_in(lua.state.gc.major_at, 10)

      {_, lua} = Lua.eval!(lua, "for i = 1, 5 do keep[i] = nil end")
      lua = Lua.gc(lua)
      assert lua.state.gc.major_at > 10
    end
  end

  describe "memory held by dropped values" do
    @dropped """
    local big = string.rep("x", 5000000)
    function drop() big = nil end
    function peek() return big end
    """

    # Bytes, not object counts: the term encoding copies every binary the state still reaches.
    defp held_bytes(%Lua{state: state}), do: byte_size(:erlang.term_to_binary(state))

    for mode <- [:minor, :major] do
      test "a closure variable set to nil after a #{mode} collection releases its old value" do
        {_, lua} = Lua.eval!(Lua.new(), @dropped)
        lua = Lua.gc(lua, mode: unquote(mode))
        assert held_bytes(lua) > 5_000_000

        {_, lua} = Lua.eval!(lua, "drop()")
        assert held_bytes(lua) < 1_000_000
        assert held_bytes(Lua.gc(lua)) < 1_000_000
      end
    end
  end

  test "private storage under any key, :__struct__ included, is a root" do
    {[a, b], lua} = Lua.eval!(Lua.new(), "return {v = 1}, {v = 2}", decode: false)

    for struct <- [Lua, State, a] do
      lua = lua |> Lua.put_private(:__struct__, struct) |> Lua.put_private(:kept, [a, b]) |> Lua.gc(mode: :major)

      assert Lua.decode!(lua, a) == [{"v", 1}]
      assert Lua.decode!(lua, b) == [{"v", 2}]
    end
  end

  test "private storage under a key that names a kind of reference is a root" do
    {[t], lua} = Lua.eval!(Lua.new(), "return {v = 1}", decode: false)

    for key <- [:tref, :udref, :lua_closure, :compiled_closure] do
      lua = lua |> Lua.put_private(key, [t]) |> Lua.gc(mode: :major)

      assert Lua.decode!(lua, t) == [{"v", 1}], "freed under #{inspect(key)}"
    end
  end

  describe "native functions that share other functions" do
    # Each level holds the one below twice, so walking a function once per path
    # to it takes 2^40 steps. A message copy does not keep that sharing either, so
    # the task builds what it needs itself and returns nothing.
    defp within_deadline(fun) do
      task = Task.async(fun)

      case Task.yield(task, 20_000) || Task.shutdown(task, :brutal_kill) do
        {:ok, result} -> result
        nil -> flunk("the collection did not finish")
      end
    end

    # Wrapping refuses a function built this way, so the host builds the value
    # itself.
    test "native functions a script composes leave a heap that collects quickly" do
      compose = fn [f, g], lua -> {[{:native_func, fn _, l -> {[f, g], l} end}], lua} end

      lua = Lua.set!(Lua.new(), [:compose], compose)

      within_deadline(fn ->
        {_, lua} =
          Lua.eval!(lua, """
          do
            local kept = {v = 1}
            f = function() return kept end
          end
          for i = 1, 40 do f = compose(f, f) end
          """)

        lua = Lua.gc(lua, mode: :major)
        {_, _} = Lua.eval!(lua, "local g = f for i = 1, 40 do g = g() end assert(g().v == 1)")
        :ok
      end)
    end

    test "Elixir functions in private storage that share others are walked once" do
      within_deadline(fn ->
        pair = fn f, g -> fn -> {f, g} end end
        shared = Enum.reduce(1..40, fn -> :ok end, fn _, f -> pair.(f, f) end)
        Lua.gc(Lua.put_private(Lua.new(), :fun, shared), mode: :major)
        :ok
      end)
    end

    # Comparing each new function with every earlier one from the same code
    # would take billions of comparisons here.
    for {what, capture} <- [
          {"different numbers", quote(do: fn i -> i end)},
          {"different tuples", quote(do: fn i -> {:item, i} end)},
          {"different functions", quote(do: fn i -> fn -> i end end)}
        ] do
      test "many functions from the same code that capture #{what} are collected quickly" do
        within_deadline(fn ->
          capture = unquote(capture)

          hold = fn value -> fn -> value end end
          funs = Enum.map(1..100_000, &hold.(capture.(&1)))
          Lua.gc(Lua.put_private(Lua.new(), :funs, funs), mode: :major)
          :ok
        end)
      end
    end

    test "functions from the same code that capture different tables are all traced" do
      {[a, b], lua} = Lua.eval!(Lua.new(), "return {v = 1}, {v = 2}", decode: false)
      hold = fn ref -> fn -> ref end end
      lua = Lua.put_private(lua, :funs, [hold.(Lua.unwrap(a)), hold.(Lua.unwrap(b))])
      lua = Lua.gc(lua, mode: :major)

      assert Lua.decode!(lua, a) == [{"v", 1}]
      assert Lua.decode!(lua, b) == [{"v", 2}]
    end

    # What two functions capture this deep does not show in the outline they are
    # filed under, so these two get one key and one mark.
    test "functions filed under one key are each traced" do
      {[a, b], lua} = Lua.eval!(Lua.new(), "return {v = 1}, {v = 2}", decode: false)
      hold = fn x, y -> fn -> {x, y} end end
      deep_a = [[[Lua.unwrap(a)]]]
      deep_b = [[[Lua.unwrap(b)]]]

      # Each pair has one capture in common, in one order and then the other, so
      # that whichever comes first the second capture still has to be looked at.
      for [one, two] <- [
            [hold.(:same, deep_a), hold.(:same, deep_b)],
            [hold.(deep_a, :same), hold.(deep_b, :same)]
          ],
          mode <- [:minor, :major] do
        assert GC.function_mark(one) == GC.function_mark(two)
        collected = lua |> Lua.put_private(:funs, [one, two]) |> Lua.gc(mode: mode)

        assert Lua.decode!(collected, a) == [{"v", 1}]
        assert Lua.decode!(collected, b) == [{"v", 2}]
      end
    end

    test "callbacks with the same mark are each traced" do
      {[a, b], lua} = Lua.eval!(Lua.new(), "return {v = 1}, {v = 2}", decode: false)
      callback = fn deep -> fn _args, lua -> {[deep |> hd() |> hd() |> hd()], lua} end end
      one = callback.([[[Lua.unwrap(a)]]])
      two = callback.([[[Lua.unwrap(b)]]])
      assert GC.function_mark(one) == GC.function_mark(two)

      lua = lua |> Lua.set!([:one], one) |> Lua.set!([:two], two)

      for mode <- [:minor, :major] do
        {results, _} = Lua.eval!(Lua.gc(lua, mode: mode), "return one().v, two().v")
        assert results == [1, 2]
      end
    end

    test "one function handed to Lua many times is collected quickly" do
      within_deadline(fn ->
        handler = fn args -> args end
        {_, lua} = Lua.encode!(Lua.new(), List.duplicate(handler, 100_000))
        Lua.gc(lua, mode: :major)
        :ok
      end)
    end

    test "a long chain of callbacks that wrap one another is collected quickly" do
      within_deadline(fn ->
        lua = Lua.new()

        chain =
          Enum.reduce(1..100_000, :none, fn _, inner ->
            {outer, _} = Lua.encode!(lua, fn _ -> [inner] end)
            outer
          end)

        Lua.gc(Lua.put_private(lua, :chain, chain), mode: :major)
        :ok
      end)
    end
  end

  test "a map in private storage may have any :__struct__" do
    {[t], lua} = Lua.eval!(Lua.new(), "return {v = 1}", decode: false)

    for name <- ["text", 1, {:a}, Lua.unwrap(t)] do
      held = %{:__struct__ => name, :x => Lua.unwrap(t)}
      lua = lua |> Lua.put_private(:held, held) |> Lua.gc(mode: :major)

      assert Lua.decode!(lua, t) == [{"v", 1}]
    end
  end

  describe "roots" do
    test "a Lua.set! callback keeps the tables it captured alive" do
      {[t], lua} = Lua.eval!(Lua.new(), "return {x = 1}", decode: false)
      t = Lua.unwrap(t)
      lua = Lua.set!(lua, [:get], fn _ -> [t] end)
      lua = Lua.gc(lua, mode: :major)

      assert {[1], _} = Lua.eval!(lua, "return get().x")
    end

    test "a callback that captured a Lua state does not pin that state's heap" do
      {_, lua} = Lua.eval!(Lua.new(), "big = {} for i = 1, 100 do big[i] = {} end")
      snapshot = lua
      lua = Lua.set!(lua, [:probe], fn _ -> [map_size(snapshot.state.tables)] end)
      {_, lua} = Lua.eval!(lua, "big = nil")
      before = map_size(lua.state.tables)

      lua = Lua.gc(lua, mode: :major)
      assert map_size(lua.state.tables) <= before - 101
    end

    test "a major collection frees unreachable userdata and what only it referenced" do
      {_, lua} = Lua.eval!(Lua.new(), "inner = {v = 1}")
      inner = lua |> Lua.get!([:inner], decode: false) |> Lua.unwrap()
      {ud, lua} = Lua.encode!(lua, {:userdata, inner})
      lua = Lua.set!(lua, [:holder], ud)
      {_, lua} = Lua.eval!(lua, "inner = nil")

      lua = Lua.gc(lua, mode: :major)
      assert map_size(lua.state.userdata) == 1
      assert {[1], lua} = Lua.eval!(lua, "return 1")
      tables = map_size(lua.state.tables)

      {_, lua} = Lua.eval!(lua, "holder = nil")
      lua = Lua.gc(lua, mode: :major)
      assert lua.state.userdata == %{}
      assert map_size(lua.state.tables) == tables - 1
    end

    test "a deep object graph is traced without deep recursion" do
      {_, lua} = Lua.eval!(Lua.new(), "local n = nil for i = 1, 200000 do n = {next = n} end chain = n")
      lua = Lua.gc(lua, mode: :major)

      assert map_size(lua.state.tables) > 200_000
      assert {[200_000], _} = Lua.eval!(lua, "local c, n = 0, chain while n do c = c + 1 n = n.next end return c")
    end
  end

  test "string.gmatch iterators leave nothing behind once unreachable" do
    {_, lua} =
      Lua.eval!(Lua.new(), """
      function step()
        local n = 0
        for w in string.gmatch("a b c", "%a") do n = n + 1 end
        return n
      end
      """)

    lua = Lua.gc(lua, mode: :major)
    baseline = {map_size(lua.state.private), map_size(lua.state.upvalue_cells)}

    lua =
      Enum.reduce(1..50, lua, fn _, lua ->
        {:ok, [3], lua} = Lua.call_function(lua, [:step], [])
        lua
      end)

    lua = Lua.gc(lua, mode: :major)
    assert {map_size(lua.state.private), map_size(lua.state.upvalue_cells)} == baseline
  end

  test "a string.gmatch iterator that survives a collection can be run to the end" do
    {_, lua} =
      Lua.eval!(Lua.new(), """
      words = string.gmatch("a b", "%a")
      first = words()
      """)

    lua = Lua.gc(lua, mode: :major)
    {["a", "b", nil], lua} = Lua.eval!(lua, "return first, words(), words()")

    lua = Lua.gc(lua, mode: :minor)
    assert {[nil], lua} = Lua.eval!(lua, "return words()")
    assert Lua.gc(lua, mode: :major)
  end

  test "rejects an unknown mode" do
    assert_raise ArgumentError, ~r/:mode must be/, fn -> Lua.gc(Lua.new(), mode: :full) end
  end

  test "closures keep their captured tables and shared cells alive" do
    {_, lua} =
      Lua.eval!(Lua.new(), """
      local data = {value = 42}
      local n = 0
      get = function() return data.value end
      inc = function() n = n + 1; return n end
      peek = function() return n end
      """)

    lua = Lua.gc(lua, mode: :major)
    {[42], lua} = Lua.eval!(lua, "return get()")
    {[1], lua} = Lua.eval!(lua, "return inc()")
    lua = Lua.gc(lua, mode: :major)
    assert {[1], _} = Lua.eval!(lua, "return peek()")
  end

  test "metatables and string methods survive" do
    {_, lua} =
      Lua.eval!(Lua.new(), """
      cls = setmetatable({}, {__index = function(_, k) return k .. "!" end})
      """)

    lua = Lua.gc(lua, mode: :major)
    assert {["hi!", "ABC"], _} = Lua.eval!(lua, "return cls.hi, ('abc'):upper()")
  end

  test ":keep roots values held only by Elixir" do
    {[t], lua} = Lua.eval!(Lua.new(), "return {answer = 42}", decode: false)
    lua = Lua.gc(lua, keep: [t], mode: :major)
    assert Lua.decode!(lua, t) == [{"answer", 42}]
  end

  test "rejects a :keep that is not a list" do
    {[t], lua} = Lua.eval!(Lua.new(), "return {}", decode: false)

    assert_raise ArgumentError, ~r/:keep must be a list/, fn -> Lua.gc(lua, keep: t) end
  end

  describe "table.sort without a comparator under gc: :auto" do
    test "keeps the values being sorted while __lt empties the table and allocates" do
      code = """
      local mt = {}
      local t = {}
      for i = 1, 30 do t[i] = setmetatable({k = 31 - i}, mt) end
      mt.__lt = function(a, b)
        for i = 1, #t do t[i] = 0 end
        for i = 1, 100 do local garbage = {i} end
        return a.k < b.k
      end
      table.sort(t)
      for i = 1, 30 do assert(t[i].k == i, i) end
      return true
      """

      assert {[true], _} = Lua.eval!(Lua.new(gc: :auto, gc_minor_after: 1, gc_major_pause: 100), code)
    end
  end

  describe "from inside a callback" do
    test "a running state is refused when nothing says what the script holds" do
      test = self()

      lua =
        Lua.set!(Lua.new(), [:look], fn _args, lua ->
          send(test, {:running, lua.state})
          {[], lua}
        end)

      Lua.eval!(lua, "look()")
      assert_received {:running, state}

      # The state alone, without the `%Lua{}` the callback was handed, does not
      # say which objects are the script's, so collecting it could free them.
      for mode <- [:auto, :minor, :major] do
        assert_raise ArgumentError, ~r/must not be called while Lua code is running/, fn ->
          GC.collect(state, [], mode)
        end
      end
    end

    setup do
      collect = fn _args, lua -> {[], Lua.gc(lua, mode: :major)} end

      {_, lua} =
        Lua.new()
        |> Lua.set!([:collect], collect)
        |> Lua.eval!("function f() local t = {v = 42} collect() return t.v end")

      [lua: lua]
    end

    test "keeps what the main chunk holds", %{lua: lua} do
      assert {[42], _} = Lua.eval!(lua, "local t = {v = 42} collect() return t.v")
    end

    test "keeps what the functions under it hold", %{lua: lua} do
      assert {[true, 42, 1], _} =
               Lua.eval!(lua, "local t = {v = 1} local ok, v = pcall(f) return ok, v, t.v")

      assert {:ok, [42], _} = Lua.call_function(lua, [:f], [])
    end

    test "can be called by call_function directly", %{lua: lua} do
      assert {:ok, [], _} = Lua.call_function(lua, [:collect], [])
    end

    # Every function compiled from source runs in the dispatcher, so the interpreted
    # kind has to be made from a compiled one.
    test "keeps what an interpreted function holds", %{lua: lua} do
      {:compiled_closure, proto, upvalues} = State.get_global(lua.state, "f")
      assert proto.instructions != []
      lua = %{lua | state: State.set_global(lua.state, "f", {:lua_closure, proto, upvalues})}

      assert {:ok, [42], _} = Lua.call_function(lua, [:f], [])
    end

    test "a minor collection does no work for the numbers of objects already deleted" do
      test_pid = self()

      measure = fn _args, lua ->
        {:reductions, before} = Process.info(self(), :reductions)
        lua = Lua.gc(lua, mode: :minor)
        {:reductions, done} = Process.info(self(), :reductions)
        send(test_pid, {:reductions, done - before})
        {[], lua}
      end

      lua = Lua.new() |> Lua.set!([:measure], measure) |> Lua.gc(mode: :major)

      assert {[], _} = Lua.eval!(lua, "for i = 1, 100000 do for _ in string.gmatch('a', 'a') do end end measure()")
      assert_received {:reductions, spent}
      assert spent < 100_000
    end

    for mode <- [:auto, :minor, :major] do
      test "frees what the callback made and no longer wants (#{mode})" do
        test_pid = self()

        work = fn _args, lua ->
          {dropped, lua} = Lua.encode!(lua, %{"v" => 1})
          {kept, lua} = Lua.encode!(lua, %{"v" => 2})
          lua = Lua.gc(lua, mode: unquote(mode), keep: [kept])
          send(test_pid, {:after, lua.state, dropped, kept})
          {[kept], lua}
        end

        lua = Lua.set!(Lua.new(gc: :auto, gc_minor_after: 1, gc_major_pause: 100), [:work], work)

        assert {[2], _} = Lua.eval!(lua, "local t = {} return work().v")

        assert_received {:after, state, {:tref, dropped}, {:tref, kept}}
        refute Map.has_key?(state.tables, dropped)
        assert Map.has_key?(state.tables, kept)
      end
    end

    test "keeps the results of the callback that called into this one" do
      outer = fn [function], lua ->
        {mine, lua} = Lua.encode!(lua, %{"v" => 7})
        {_, lua} = Lua.call_function!(lua, function, [])
        {[mine], lua}
      end

      inner = fn _args, lua -> {[], Lua.gc(lua, mode: :major)} end

      lua = Lua.new() |> Lua.set!([:outer], outer) |> Lua.set!([:inner], inner)

      assert {[7], _} = Lua.eval!(lua, "return outer(function() inner() end).v")
    end
  end

  describe "what only one thing holds on to" do
    test "a table in private storage" do
      {[t], lua} = Lua.eval!(Lua.new(), "return {v = 1}", decode: false)
      lua = Lua.put_private(lua, :kept, t)
      lua = Lua.gc(lua, mode: :major)

      assert Lua.decode!(lua, Lua.get_private!(lua, :kept)) == [{"v", 1}]
    end

    test "a table that is part of a private storage key" do
      {[t], lua} = Lua.eval!(Lua.new(), "return {v = 1}", decode: false)
      lua = Lua.put_private(lua, {:owner, Lua.unwrap(t)}, "alice")

      for mode <- [:minor, :major] do
        assert lua |> Lua.gc(mode: mode) |> Lua.decode!(t) == [{"v", 1}]
      end
    end

    test "the metatable of a table with an array part" do
      {_, lua} = Lua.eval!(Lua.new(), "t = setmetatable({1, 2, 3}, {__index = {v = 1}})")
      lua = Lua.gc(lua, mode: :major)

      assert {[3, 1], _} = Lua.eval!(lua, "return #t, t.v")
    end

    test "a table used as a key" do
      {_, lua} = Lua.eval!(Lua.new(), "t = {} t[{v = 1}] = true")
      lua = Lua.gc(lua, mode: :major)

      assert {[1], _} = Lua.eval!(lua, "return (next(t)).v")
    end

    test "a closure variable, through two minor collections" do
      {_, lua} = Lua.eval!(Lua.new(), "holder = {}")
      lua = Lua.gc(lua, mode: :major)
      {_, lua} = Lua.eval!(lua, "local n = 1 holder.f = function() return n end")
      lua = lua |> Lua.gc(mode: :minor) |> Lua.gc(mode: :minor)

      assert {[1], _} = Lua.eval!(lua, "return holder.f()")
    end
  end

  describe "a function held without :keep" do
    # The collector frees the variables such a function closed over. Calling it has to
    # fail, or `if limit and x > limit` quietly takes the other branch.
    defp freed(script) do
      {[function], lua} = Lua.eval!(Lua.new(sandboxed: []), script, decode: false)
      {function, Lua.gc(lua, mode: :major)}
    end

    for {name, script} <- [
          {"reads a captured local", "local limit = 100 return function(x) return x > (limit or 1000) end"},
          {"calls a method on a captured table", "local t = {} return function() return t.name end"},
          {"writes a field of a captured table", "local t = {} return function() t.name = 1 end"},
          {"reads a global in a loaded chunk",
           "local f = load('return function() return x end', 'c', 't', {x = 1}) return f()"}
        ] do
      test "raises an error naming :keep when it #{name}" do
        {function, lua} = freed(unquote(script))

        assert_raise Lua.RuntimeException, ~r/captured variables are not in this Lua state.*:keep/s, fn ->
          Lua.call_function!(lua, function, [500])
        end
      end
    end

    test "works when it was passed in :keep" do
      {[function], lua} = Lua.eval!(Lua.new(), "local n = 41 return function() return n + 1 end", decode: false)

      assert {[42], _} = Lua.call_function!(Lua.gc(lua, mode: :major, keep: [function]), function, [])
    end
  end

  describe "a collection while Lua is suspended, followed by a caught error" do
    # The protected call's entry state predates the collection. Recovering from the
    # error must keep the collector's bookkeeping from the raise site, or a
    # later minor collection frees objects the heap still holds live.
    @step "function step() for i = 1, 50 do local t = {i} end return 1 end"

    defp serving(lua) do
      Lua.set!(lua, [:serve], fn _args, lua ->
        Lua.GCCheck.collect_inside(lua, fn lua ->
          {:ok, results, lua} = Lua.call_function(lua, [:step], [])
          {results, lua}
        end)
      end)
    end

    test "a table written into an old table before the collection survives a pcall error after it" do
      {_, lua} = Lua.eval!(serving(Lua.new()), @step <> " holder = {}")
      lua = Lua.gc(lua, mode: :major)

      {[false], lua} =
        Lua.eval!(lua, """
        local ok = pcall(function()
          holder.x = {v = 7}
          serve()
          error("boom")
        end)
        return ok
        """)

      assert_minor_keeps_live(lua)
      lua = Lua.gc(lua, mode: :minor)
      assert {[7], _} = Lua.eval!(lua, "return holder.x.v")
    end

    test "the same through the message handler of xpcall" do
      {_, lua} = Lua.eval!(serving(Lua.new()), @step <> " holder = {}")
      lua = Lua.gc(lua, mode: :major)

      {[false], lua} =
        Lua.eval!(lua, """
        local ok = xpcall(function()
          holder.x = {v = 7}
          serve()
          error("boom")
        end, function(msg) return msg end)
        return ok
        """)

      assert_minor_keeps_live(lua)
      lua = Lua.gc(lua, mode: :minor)
      assert {[7], _} = Lua.eval!(lua, "return holder.x.v")
    end

    test "the same through Lua.call_function's error path" do
      {_, lua} =
        Lua.eval!(
          serving(Lua.new()),
          @step <> " holder = {} function f() holder.x = {v = 7} serve() error('boom') end"
        )

      lua = Lua.gc(lua, mode: :major)
      {:error, _, lua} = Lua.call_function(lua, [:f], [])
      assert lua.state.running == false

      assert_minor_keeps_live(lua)
      lua = Lua.gc(lua, mode: :minor)
      assert {[7], _} = Lua.eval!(lua, "return holder.x.v")
    end

    test "a closure cell created before the collection survives a pcall error after it" do
      {_, lua} = Lua.eval!(serving(Lua.new()), @step <> " holder = {}")
      lua = Lua.gc(lua, mode: :major)

      {_, lua} =
        Lua.eval!(lua, """
        pcall(function()
          local t = {v = 7}
          holder.f = function() return t end
          serve()
          error("boom")
        end)
        """)

      assert_minor_keeps_live(lua)
      lua = Lua.gc(lua, mode: :minor)
      assert {[7], _} = Lua.eval!(lua, "return holder.f().v")
    end

    test "a closure cell survives a Lua.call_function error after the collection" do
      {_, lua} =
        Lua.eval!(
          serving(Lua.new()),
          @step <> " holder = {} function f() local n = 42 holder.g = function() return n end serve() error('boom') end"
        )

      lua = Lua.gc(lua, mode: :major)
      {:error, _, lua} = Lua.call_function(lua, [:f], [])

      assert_minor_keeps_live(lua)
      lua = Lua.gc(lua, mode: :minor)
      assert {[42], _} = Lua.eval!(lua, "return holder.g()")
    end
  end

  test "is allowed again after a call returns or raises" do
    {_, lua} = Lua.eval!(Lua.new(), "function boom() error('x') end")
    {[false, _], lua} = Lua.eval!(lua, "return pcall(boom)")
    {:error, _, lua} = Lua.call_function(lua, [:boom], [])
    assert lua.state.running == false
    assert %Lua{} = Lua.gc(lua, mode: :major)
  end

  describe "the instruction budget after a freed-value error" do
    # A script can trap the error with pcall, so what the failed call ran has to stay
    # charged. Otherwise it can repeat the call for as long as it likes.
    defp charged(engine, tail) do
      script = """
      local n = 5 local t = {}
      return function() local s = 0 for i = 1, 1000 do s = s + i end #{tail} end
      """

      {[function], lua} = Lua.eval!(Lua.new(max_instructions: 1_000_000), script, decode: false)
      lua = Lua.gc(lua, mode: :major)

      function =
        case {engine, Lua.unwrap(function)} do
          {:dispatcher, {:compiled_closure, _, _} = compiled} -> compiled
          {:interpreter, {:compiled_closure, proto, upvalues}} -> {:lua_closure, proto, upvalues}
        end

      lua = %{lua | state: State.set_global(lua.state, "f", function)}
      {_, lua} = Lua.eval!(lua, "for i = 1, 10 do assert(not pcall(f)) end")
      lua.state.instruction_count
    end

    for engine <- [:dispatcher, :interpreter],
        {name, tail} <- [
          {"returns a freed variable", "return n"},
          {"reads a field of a freed table", "return t.x"},
          {"calls a method of a freed table", "return t:x()"},
          {"writes a freed table", "t.x = 1"},
          {"indexes a freed table by number", "return t[1]"},
          {"measures a freed table", "return #t"}
        ] do
      test "is charged when the #{engine} #{name}" do
        assert charged(unquote(engine), unquote(tail)) == charged(unquote(engine), "error('x')")
      end
    end
  end

  describe "a table or userdata held without :keep" do
    # The default failure printed the whole heap, so a script's data reached whatever
    # logs the host's errors.
    defp freed_value(value) do
      {_, lua} =
        Lua.eval!(
          Lua.new(exclude: [[:debug, :getmetatable]]),
          "for i = 1, 60 do _G['s' .. i] = {password = 'hunter2'} end"
        )

      lua = Lua.put_private(lua, :secret, "hunter2")
      {_, lua} = Lua.encode!(lua, {:userdata, "hunter2"})
      {reference, lua} = Lua.encode!(lua, value)
      lua = Lua.gc(lua, mode: :major)
      {reference, %{lua | state: State.set_global(lua.state, "v", reference)}}
    end

    defp assert_named(exception) do
      message = Exception.message(exception)

      assert %Lua.RuntimeException{} = exception
      assert message =~ ~r/not in this Lua state.*:keep/s
      refute inspect(exception, limit: :infinity, printable_limit: :infinity) =~ "hunter2"
      refute message =~ "hunter2"
      assert byte_size(message) < 400
    end

    for script <- [
          "return v.x",
          "return v[1]",
          "return #v",
          "return next(v)",
          "return rawget(v, 1)",
          "return rawlen(v)",
          "return pairs(v)",
          "return tostring(v)",
          "return getmetatable(v)",
          "return debug.getmetatable(v)",
          "return table.unpack(v)",
          "return table.concat(v)",
          "return table.move(v, 1, 1, 2)",
          "v.x = 1",
          "v[1] = 1",
          "rawset(v, 1, 1)",
          "table.insert(v, 1)",
          "table.sort(v)",
          "table.remove(v)",
          "setmetatable(v, {})",
          "for k in ipairs(v) do end",
          "local u = setmetatable({}, {__index = v}) return u.x",
          "local u = setmetatable({}, {__newindex = v}) u.x = 1",
          "local u = setmetatable({}, v) return u.x",
          "return v == v",
          "return v .. 'a'",
          "return v + 1",
          "v:method()",
          "return string.gsub('a', 'a', v)",
          "print(v)",
          "return v"
        ] do
      test "a script running #{inspect(script)} raises without the heap" do
        {_, lua} = freed_value(%{a: 1})

        exception = assert_raise Lua.RuntimeException, fn -> Lua.eval!(lua, unquote(script)) end
        assert_named(exception)
      end
    end

    test "the host's own reads and writes raise without the heap" do
      {table, lua} = freed_value(%{a: 1})

      for read <- [
            fn -> Lua.get!(lua, [:v, :x]) end,
            fn -> Lua.get!(lua, [:v]) end,
            fn -> Lua.set!(lua, [:v, :x], 1) end,
            fn -> Lua.set!(lua, [:v, :x, :y], 1) end,
            fn -> Lua.decode!(lua, table) end,
            fn -> Lua.decode_list!(lua, [table]) end,
            fn -> Lua.call_function!(lua, [:v, :x], []) end,
            fn -> Lua.call_function!(lua, [:next], [table]) end
          ] do
        assert_named(assert_raise(Lua.RuntimeException, read))
      end

      assert {:error, exception, _} = Lua.call_function(lua, [:v, :x], [])
      assert_named(exception)
      assert {:error, exception, _} = Lua.call_function(lua, [:next], [table])
      assert_named(exception)
    end

    test "userdata raises the same way" do
      {userdata, lua} = freed_value({:userdata, :mine})

      assert_named(assert_raise(Lua.RuntimeException, fn -> Lua.decode!(lua, userdata) end))
      assert_named(assert_raise(Lua.RuntimeException, fn -> Lua.eval!(lua, "return v") end))
    end

    test "a later collection leaves a freed reference to fail when it is used" do
      {_, lua} = freed_value(%{a: 1})
      lua = Lua.gc(lua, mode: :major)

      assert_named(assert_raise(Lua.RuntimeException, fn -> Lua.eval!(lua, "return v.a") end))
    end

    test "debug.getupvalue raises for a freed variable, as reading it does" do
      script = "local n = 5 return function() return n end"
      {[function], lua} = Lua.eval!(Lua.new(sandboxed: []), script, decode: false)
      lua = Lua.gc(lua, mode: :major)
      lua = %{lua | state: State.set_global(lua.state, "f", Lua.unwrap(function))}

      assert_raise Lua.RuntimeException, ~r/captured variables are not in this Lua state/, fn ->
        Lua.eval!(lua, "return debug.getupvalue(f, 1)")
      end
    end
  end

  describe "a function used on a state that did not make it" do
    # Nothing here collects. The two states count their objects alike, so only
    # how a cell is named keeps one's function off the other's variables.
    for engine <- [:compiled, :interpreted] do
      @tag engine: engine
      test "#{engine}: reads and writes none of that state's variables", %{engine: engine} do
        {[get, set], _a} =
          on_engine(Lua.new(), "local n = 'of A' return function() return n end, function(v) n = v end", engine)

        {_, b} = on_engine(Lua.new(), "local secret = 'of B' function keep() return secret end", engine)

        assert {:error, error, _} = Lua.call_function(b, get, [])
        assert Exception.message(error) =~ "captured variables are"

        # A write has nothing to read first, so it lands where no one looks.
        {:ok, [], b} = Lua.call_function(b, set, ["written"])
        assert {:ok, ["of B"], _} = Lua.call_function(b, "keep", [])
      end

      @tag engine: engine
      test "#{engine}: a function whose state was dropped fails instead of naming a later variable", %{engine: engine} do
        lua =
          Lua.set!(Lua.new(), [:dropped], fn [make], lua ->
            {[made | _], _dropped} = Lua.call_function!(lua, make, [])
            {[made], lua}
          end)

        source = """
        local function make() local secret = 'mine' return function() return secret end end
        local get = dropped(make)
        local other = 'not yours'
        local function hold() return other end
        return pcall(get)
        """

        {[ok, message], _} = on_engine(lua, source, engine)

        assert ok == false
        assert message =~ "captured variables are"
      end
    end

    test "a state made after the node's integer counter has come round fails the same way" do
      on_one_scheduler(fn ->
        mark = :erlang.unique_integer([:positive])
        {[get], _a} = Lua.eval!(Lua.new(), "local n = 'of A' return function() return n end")

        other = Lua.new()
        come_round(mark, 0x10000000)
        {_, b} = Lua.eval!(other, "local secret = 'of B' function keep() return secret end")

        assert {:error, error, _} = Lua.call_function(b, get, [])
        assert Exception.message(error) =~ "captured variables are"
      end)
    end

    test "a gmatch iterator finds nothing left to match" do
      {[iterator], _} = Lua.eval!(Lua.new(), "return string.gmatch('a b c', '%a')")
      {_, other} = Lua.eval!(Lua.new(), "local secret = 'other' keep = function() return secret end")

      assert {:ok, [nil], _} = Lua.call_function(other, iterator, [])
    end
  end

  # The low bits of a unique integer repeat once each scheduler has made
  # millions of them, so the caller has to stay on one. How many depends on the
  # number of schedulers, and it is never more than 2 to the 28th.
  defp on_one_scheduler(fun) do
    {_pid, monitor} = :erlang.spawn_opt(fun, [:monitor, {:scheduler, 1}])

    receive do
      {:DOWN, ^monitor, :process, _, reason} -> assert reason == :normal
    end
  end

  defp come_round(mark, tries) when tries > 0 do
    if Integer.mod(:erlang.unique_integer([:positive]) - mark, 0x10000000) != 0,
      do: come_round(mark, tries - 1)
  end

  defp on_engine(lua, source, :compiled), do: Lua.eval!(lua, source)

  defp on_engine(lua, source, :interpreted) do
    {:ok, ast} = Lua.Parser.parse(source)
    {:ok, proto} = Lua.Compiler.compile(ast, source: "test.lua", bytecode: false)
    {:ok, results, state} = Lua.VM.execute(proto, lua.state)
    {results, %{lua | state: state}}
  end
end
