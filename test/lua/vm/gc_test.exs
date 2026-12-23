defmodule Lua.VM.GCTest do
  @moduledoc """
  Pins `Lua.gc/2`: what each mode frees and keeps, that the write barrier
  covers every VM write path, how `:auto` paces itself, and that collection
  is refused while Lua code is running.
  """

  use ExUnit.Case, async: true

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
      assert lua.state.gc_young_from == lua.state.table_next_id
      assert lua.state.gc_remembered == %{}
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
      assert lua.state.gc_young_from == lua.state.table_next_id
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

    test "a value replaced inside gc_reentrant/2 is released" do
      host = fn _args, lua ->
        Lua.gc_reentrant(lua, fn lua ->
          {:ok, results, lua} = Lua.call_function(lua, [:drop], [])
          {results, lua}
        end)
      end

      {_, lua} = Lua.eval!(Lua.set!(Lua.new(), [:host], host), @dropped)
      {_, lua} = Lua.eval!(lua, "host()")

      assert held_bytes(lua) < 1_000_000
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

  describe "refuses to run while Lua frames are active" do
    # A script sees only the generic text of a host exception, and a collection that
    # wrongly runs can make the script fail for another reason. So the callback reports
    # what it was told.
    setup do
      test_pid = self()

      collect = fn _args, lua ->
        try do
          {[], Lua.gc(lua, mode: :major)}
        rescue
          error in ArgumentError ->
            send(test_pid, {:refused, Exception.message(error)})
            reraise error, __STACKTRACE__
        end
      end

      {_, lua} =
        Lua.new()
        |> Lua.set!([:collect], collect)
        |> Lua.eval!("function f() local t = {v = 42} collect() return t.v end")

      [lua: lua]
    end

    defp assert_refused do
      assert_received {:refused, message}
      assert message =~ "must not be called while Lua code is running"
    end

    test "from a callback in the main chunk", %{lua: lua} do
      assert_raise Lua.RuntimeException, ~r/must not be called while Lua code is running/, fn ->
        Lua.eval!(lua, "local t = {v = 42} collect() return t.v")
      end

      assert_refused()
    end

    test "from a callback inside a pcall'd function", %{lua: lua} do
      assert {[false, "error in host function"], _} =
               Lua.eval!(lua, "local t = {v = 42} return pcall(function() collect() end)")

      assert_refused()
    end

    test "from a callback reached through call_function", %{lua: lua} do
      assert {:error, %Lua.RuntimeException{}, _} = Lua.call_function(lua, [:f], [])
      assert_refused()
    end

    test "from a callback that call_function calls directly", %{lua: lua} do
      assert {:error, %Lua.RuntimeException{}, _} = Lua.call_function(lua, [:collect], [])
      assert_refused()
    end

    # Every function compiled from source runs in the dispatcher, so the interpreted
    # kind has to be made from a compiled one.
    test "from a callback reached through an interpreted function", %{lua: lua} do
      {:compiled_closure, proto, upvalues} = State.get_global(lua.state, "f")
      assert proto.instructions != []
      lua = %{lua | state: State.set_global(lua.state, "f", {:lua_closure, proto, upvalues})}

      assert {:error, %Lua.RuntimeException{}, _} = Lua.call_function(lua, [:f], [])
      assert_refused()
    end
  end

  describe "what only one thing holds on to" do
    test "a table in private storage" do
      {[t], lua} = Lua.eval!(Lua.new(), "return {v = 1}", decode: false)
      lua = Lua.put_private(lua, :kept, t)
      lua = Lua.gc(lua, mode: :major)

      assert Lua.decode!(lua, Lua.get_private!(lua, :kept)) == [{"v", 1}]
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

    defp serving do
      {_, lua} =
        Lua.new()
        |> Lua.set!([:serve], fn _args, lua ->
          Lua.gc_reentrant(lua, fn lua ->
            {:ok, results, lua} = Lua.call_function(lua, [:make], [])
            {results, lua}
          end)
        end)
        |> Lua.eval!("function make() return {v = 7} end")

      lua
    end

    test "the result of gc_reentrant/2" do
      assert {[7], _} = Lua.eval!(serving(), "return serve().v")
    end

    test "userdata held by a Lua function waiting for gc_reentrant/2" do
      lua =
        serving()
        |> Lua.set!([:wrap], fn _args, lua ->
          {userdata, lua} = Lua.encode!(lua, {:userdata, :payload})
          {[userdata], lua}
        end)
        |> Lua.set!([:unwrap], fn [{:udref, id}], lua -> {[Atom.to_string(lua.state.userdata[id])], lua} end)

      assert {["payload"], _} = Lua.eval!(lua, "local u = wrap() serve() return unwrap(u)")
    end
  end

  describe "gc_reentrant/2" do
    @churn """
    function churn()
      local t = {}
      for i = 1, 200 do t[i] = {i} end
      published = {from_churn = true}
      return #t
    end
    """

    # `host()` reenters Lua while its caller is suspended, as a host that serves another call
    # during a wait does, and reports the heap around the collection.
    defp reentering(name, function) do
      owner = self()

      Lua.set!(Lua.new(), [name], fn _args, lua ->
        {n, collected} =
          Lua.gc_reentrant(lua, fn lua ->
            {:ok, [n], lua} = Lua.call_function(lua, [function], [])
            send(owner, {:before, Map.keys(lua.state.tables)})
            {n, lua}
          end)

        send(owner, {:after, Map.keys(collected.state.tables)})
        {[n], collected}
      end)
    end

    test "frees what the reentrant call left and keeps the suspended caller's objects" do
      {_, lua} = Lua.eval!(reentering(:host, :churn), @churn)
      lua = Lua.gc(lua, mode: :major)

      {[7, 200, true], lua} =
        Lua.eval!(lua, """
        local before = {value = 7}
        local n = host()
        return before.value, n, published.from_churn
        """)

      assert_received {:before, before}
      assert_received {:after, kept}
      assert length(before) - length(kept) >= 200
      assert lua.state.entry_depth == 0

      # Never more aggressive than a full trace of the finished state.
      live = Map.keys(Lua.gc(lua, mode: :major).state.tables)
      assert Enum.reject(live, &(&1 in kept or &1 >= lua.state.gc_young_from)) == []
    end

    test "nests: an inner collection keeps the middle call's objects" do
      lua = reentering(:inner_host, :churn)

      lua =
        Lua.set!(lua, [:outer_host], fn _args, lua ->
          Lua.gc_reentrant(lua, fn lua ->
            {:ok, results, lua} = Lua.call_function(lua, [:middle], [])
            {results, lua}
          end)
        end)

      {_, lua} =
        Lua.eval!(
          lua,
          @churn <>
            """
            function middle()
              local mine = {value = 5}
              local n = inner_host()
              return mine.value + n
            end
            """
        )

      assert {[205, 9], _} =
               Lua.eval!(lua, "local outer = {value = 9} local r = outer_host() return r, outer.value")
    end

    test "refuses a function that returns at another entry depth" do
      lua =
        Lua.set!(Lua.new(), [:host], fn _args, lua ->
          Lua.gc_reentrant(lua, fn _lua -> {[], Lua.new()} end)
        end)

      assert_raise Lua.RuntimeException, ~r/same entry depth/, fn -> Lua.eval!(lua, "host()") end
    end
  end

  describe "gc_reentrant/2 and :max_instructions" do
    # How many calls a script gets served before its budget runs out.
    defp calls_within_budget(serve) do
      lua = Lua.new(max_instructions: 1_000)
      {_, lua} = Lua.eval!(lua, "function work() local t = {} for i = 1, 100 do t[i] = {i} end end")

      lua =
        Lua.set!(lua, [:serve], fn _args, lua ->
          send(self(), :served)
          {[], serve.(lua)}
        end)

      assert_raise Lua.RuntimeException, ~r/instruction budget exceeded/, fn ->
        Lua.eval!(lua, "while true do serve() end")
      end

      count_served(0)
    end

    defp count_served(n) do
      receive do
        :served -> count_served(n + 1)
      after
        0 -> n
      end
    end

    test "calls served through it are charged to the waiting script as before" do
      call = fn lua ->
        {:ok, _, lua} = Lua.call_function(lua, [:work], [])
        lua
      end

      plain = calls_within_budget(call)
      collecting = calls_within_budget(fn lua -> elem(Lua.gc_reentrant(lua, &{[], call.(&1)}), 1) end)

      assert plain > 1
      assert collecting == plain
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

  describe "gc_reentrant/2 given back an earlier state" do
    # A host that discards the reentrant call, say on an error, hands back a state from before
    # the fence. Collecting it would free what the suspended Lua frames hold.
    @handlers """
    function handle() local t = {} return 1 end
    function bad() error('request failed') end
    function mk(v) return function() return v end end
    """

    defp served(serve) do
      {_, lua} = Lua.eval!(Lua.new(), @handlers)
      lua = Lua.gc(lua, mode: :major)

      Lua.set!(lua, [:serve], fn _args, outer ->
        Lua.gc_reentrant(outer, fn inner -> serve.(outer, inner) end)
      end)
    end

    defp rollback(outer, _inner), do: {[1], outer}

    test "keeps a local table" do
      lua = served(&rollback/2)
      assert {[1, 7], _} = Lua.eval!(lua, "local mine = {value = 7} local s = serve() return s, mine.value")
    end

    test "keeps a local closure and what it closed over" do
      lua = served(&rollback/2)
      assert {[500], _} = Lua.eval!(lua, "local f = mk(500) serve() return f()")
    end

    test "keeps a table held by a pcall'd function" do
      lua = served(&rollback/2)
      assert {[true, 7], _} = Lua.eval!(lua, "return pcall(function() local m = {v = 7} serve() return m.v end)")
    end

    test "keeps a value being built up over several calls" do
      lua = served(&rollback/2)

      assert {[3, 1], _} =
               Lua.eval!(lua, "local parts = {} for i = 1, 3 do parts[i] = {i} serve() end return #parts, parts[1][1]")
    end

    test "the same when the host rescues call_function!/3 and returns the outer state" do
      lua =
        served(fn outer, inner ->
          try do
            Lua.call_function!(inner, [:bad], [])
          rescue
            Lua.RuntimeException -> {["failed"], outer}
          end
        end)

      assert {["failed", 100], _} = Lua.eval!(lua, "local f = mk(100) local s = serve() return s, f()")
    end

    test "a later call that returns its own state is still collected" do
      lua =
        served(fn outer, inner ->
          {:ok, _, inner} = Lua.call_function(inner, [:handle], [])
          if Process.put(:served_once, true), do: {[1], inner}, else: {[1], outer}
        end)

      {[tables], _} =
        lua
        |> Lua.set!([:count], fn _args, lua -> {[map_size(lua.state.tables)], lua} end)
        |> Lua.eval!("serve() local n = count() for i = 1, 20 do serve() end return count() - n")

      assert tables == 0
    end

    test "is still told apart after a major collection" do
      earlier =
        Enum.reduce(1..3, Lua.new(), fn _, lua ->
          {_, lua} = Lua.gc_reentrant(lua, &{nil, &1})
          lua
        end)

      {_, earlier} = Lua.eval!(earlier, "for i = 1, 10 do local t = {} end")
      later = Lua.gc(earlier, mode: :major)

      {_, returned} = Lua.gc_reentrant(later, fn _ -> {nil, earlier} end)

      assert returned.state.tables == earlier.state.tables
    end
  end

  describe "gc_reentrant/2 followed by a caught error" do
    # The protected call's entry state predates the fence. Recovering from the
    # error must keep the collector's bookkeeping from the raise site, or a
    # minor collection frees objects the heap still holds live.
    @step "function step() for i = 1, 50 do local t = {i} end return 1 end"

    defp serving(lua) do
      Lua.set!(lua, [:serve], fn _args, lua ->
        Lua.gc_reentrant(lua, fn lua ->
          {:ok, results, lua} = Lua.call_function(lua, [:step], [])
          {results, lua}
        end)
      end)
    end

    test "a table written into an old table before the fence survives a pcall error after it" do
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
      assert lua.state.entry_depth == 0

      assert_minor_keeps_live(lua)
      lua = Lua.gc(lua, mode: :minor)
      assert {[7], _} = Lua.eval!(lua, "return holder.x.v")
    end

    test "a closure cell created before the fence survives a pcall error after it" do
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

    test "a closure cell survives a Lua.call_function error after the fence" do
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
    assert lua.state.entry_depth == 0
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
      {_, lua} = Lua.eval!(Lua.new(), "for i = 1, 60 do _G['s' .. i] = {password = 'hunter2'} end")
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
end
