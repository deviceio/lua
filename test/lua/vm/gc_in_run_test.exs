defmodule Lua.VM.GCInRunTest do
  @moduledoc """
  What collecting while a script runs must not take away, and what it has to
  free. `Lua.VM.GCInEvalTest` covers the roots of running and waiting frames.
  """
  use ExUnit.Case, async: true

  alias Lua.VM.GC
  alias Lua.VM.State

  # Collects at every allocation, with a major collection now and then.
  @eager [gc: :auto, gc_minor_after: 1, gc_major_pause: 100]

  # Enough allocations to collect several times.
  @churn "for i = 1, 12 do local t = {{}} local f = function() return t end end"

  describe "what a callback holds" do
    @setup_script """
    function churn() for i = 1, 500 do local t = {{}} local f = function() return t end end end
    function mk() return {v = 1} end
    function take(x) x = nil churn() end
    function set() cfg = {v = 1} end
    function unset() cfg = nil churn() end
    function bad() error({v = 1}) end
    function iterator() return string.gmatch('a b c', '%a') end
    function register() reg = {f = (function() local n = {v = 7} return function() return n.v end end)()} return reg end
    function clear() reg.f = nil churn() end
    """

    test "the result of call_function" do
      assert_held(fn lua ->
        {[t], lua} = call(lua, :mk)
        {_, lua} = call(lua, :churn)
        {[Lua.decode!(lua, t)], lua}
      end)
    end

    test "the result of call_function!" do
      assert_held(fn lua ->
        {[t], lua} = Lua.call_function!(lua, [:mk], [])
        {_, lua} = Lua.call_function!(lua, [:churn], [])
        {[Lua.decode!(lua, t)], lua}
      end)
    end

    test "the result of eval!" do
      assert_held(fn lua ->
        {[t], lua} = Lua.eval!(lua, "return {v = 1}", decode: false)
        {_, lua} = call(lua, :churn)
        {[Lua.decode!(lua, Lua.unwrap(t))], lua}
      end)
    end

    test "a function returned by eval!" do
      assert_held(
        fn lua ->
          {[f], lua} = Lua.eval!(lua, "local n = {v = 7} return function() return n.v end")
          {_, lua} = call(lua, :churn)
          {:ok, result, lua} = Lua.call_function(lua, f, [])
          {result, lua}
        end,
        [7]
      )
    end

    test "what encode! made, also after a callee dropped it" do
      for name <- [:churn, :take] do
        assert_held(fn lua ->
          {t, lua} = Lua.encode!(lua, %{"v" => 1})
          {_, lua} = call(lua, name, if(name == :take, do: [t], else: []))
          {[Lua.decode!(lua, t)], lua}
        end)
      end
    end

    test "userdata that encode! made" do
      assert_held(
        fn lua ->
          {u, lua} = Lua.encode!(lua, {:userdata, URI.parse("http://a")})
          {_, lua} = call(lua, :churn)
          {[Lua.decode!(lua, u) == {:userdata, URI.parse("http://a")}], lua}
        end,
        [true]
      )
    end

    test "the value of an error" do
      assert_held(fn lua ->
        {:error, error, lua} = Lua.call_function(lua, [:bad], [])
        {_, lua} = call(lua, :churn)
        {[Lua.decode!(lua, error.value)], lua}
      end)
    end

    test "a value read with get!, while Lua still reaches it" do
      assert_held(fn lua ->
        {_, lua} = call(lua, :set)
        t = lua |> Lua.get!([:cfg], decode: false) |> Lua.unwrap()
        {_, lua} = call(lua, :churn)
        {[Lua.decode!(lua, t)], lua}
      end)
    end

    # An automatic collection frees nothing older than the call that runs it, so
    # what the callback got stays even after a later call drops it. Lua.gc/2 is
    # what frees it, unless it is in :keep.
    test "a value read with get!, also after a later call dropped it" do
      assert_held(fn lua ->
        {_, lua} = call(lua, :set)
        t = lua |> Lua.get!([:cfg], decode: false) |> Lua.unwrap()
        {_, lua} = call(lua, :unset)
        {[Lua.decode!(lua, t)], lua}
      end)
    end

    test "after Lua dropped it and the callback's own Lua.gc, only what is in :keep" do
      assert_held(
        fn lua ->
          {_, lua} = call(lua, :set)
          t = lua |> Lua.get!([:cfg], decode: false) |> Lua.unwrap()
          {_, lua} = call(lua, :unset)
          kept = Lua.gc(lua, mode: :major, keep: [t])
          dropped = Lua.gc(lua, mode: :major)

          {[Lua.decode!(kept, t), catch_error(Lua.decode!(dropped, t)).__struct__], dropped}
        end,
        [[{"v", 1}], Lua.RuntimeException]
      )
    end

    test "a function inside a decoded result, also after a later call dropped it" do
      assert_held(
        fn lua ->
          {[t], lua} = call(lua, :register)
          [{"f", f}] = Lua.decode!(lua, t)
          {_, lua} = call(lua, :clear)
          {:ok, result, lua} = Lua.call_function(lua, f, [])
          {result, lua}
        end,
        [7]
      )
    end

    test "a gmatch iterator that a call returned" do
      assert_held(
        fn lua ->
          {[it], lua} = Lua.call_function!(lua, [:iterator], [])
          {_, lua} = call(lua, :churn)
          {:ok, result, lua} = Lua.call_function(lua, it, [])
          {result, lua}
        end,
        ["a"]
      )
    end

    test "the results of an outer callback, when an inner one collects by hand" do
      lua =
        script()
        |> Lua.set!([:inner], fn _, lua ->
          {_, lua} = call(lua, :mk)
          {[], Lua.gc(lua, mode: :major)}
        end)
        |> Lua.set!([:outer], fn _, lua ->
          {[t], lua} = call(lua, :mk)
          {:ok, _, lua} = Lua.call_function(lua, [:inner], [])
          {_, lua} = call(lua, :churn)
          {[t], lua}
        end)

      assert {[1], _lua} = Lua.eval!(lua, "return outer().v")
    end

    defp script do
      {_, lua} = Lua.eval!(Lua.new(@eager), @setup_script)
      lua
    end

    # Runs `callback` as a host function called from Lua, and looks at what it
    # read there, where the results of its calls are still held.
    defp assert_held(callback, expected \\ [[{"v", 1}]]) do
      test = self()

      lua =
        Lua.set!(script(), [:cb], fn _, lua ->
          {result, lua} = callback.(lua)
          send(test, {:read, result})
          {[], lua}
        end)

      Lua.eval!(lua, "cb()")
      assert_received {:read, ^expected}
    end
  end

  describe "an object made by a loop and stored in something older" do
    @prelude """
    OLD = {} OLDMT = {} old3 = setmetatable({}, OLDMT) NISINK = {} NI = setmetatable({}, {__newindex = NISINK})
    do local up setup = function(x) up = x end getup = function() return up end end
    NF = setmetatable({}, {__newindex = function(t, k, x) churn(20) old.nf = x end})
    SETENV, GETENV = load('return function(x) ev = x end, function() return ev end', 'c', 't', {})()
    function churn(n) for i = 1, n do local t = {{}} local f = function() return t end end end
    """

    # One way to store each, and how to read it back.
    @stores [
      {"a field", "old.k = {v = i}", "old.k.v"},
      {"an array slot", "old[i] = {v = i}", "old[i].v"},
      {"a key", "for k in pairs(old) do old[k] = nil end old[{v = i}] = true", "next(old).v"},
      {"float keys", "old[math.huge] = {v = i} old[-math.huge] = {v = i}",
       "math.min(old[math.huge].v, old[-math.huge].v)"},
      {"rawset", "rawset(old, 'r', {v = i})", "old.r.v"},
      {"table.insert", "table.insert(old, 1, {v = i})", "old[1].v"},
      {"table.move", "table.move({{v = i}}, 1, 1, 5, old)", "old[5].v"},
      {"table.sort", "old[1] = {v = i} old[2] = {v = i} table.sort(old, function(a, b) return a.v < b.v end)",
       "old[2].v"},
      {"a global", "G1 = {v = i}", "G1.v"},
      {"_G", "_G['G2'] = {v = i}", "G2.v"},
      {"an upvalue", "setup({v = i})", "getup().v"},
      {"debug.setupvalue", "debug.setupvalue(getup, 1, {v = i})", "getup().v"},
      {"setmetatable", "setmetatable(old2, {__index = {z = i}})", "old2.z"},
      {"debug.setmetatable", "debug.setmetatable(old2, {__index = {z = i}})", "old2.z"},
      {"a metatable field", "OLDMT.__index = {z = i}", "old3.z"},
      {"the string metatable", "getmetatable('').__index.sm = {v = i}", "(''). sm.v"},
      {"package.loaded", "package.loaded.mm = {v = i}", "require('mm').v"},
      {"package.preload",
       "package.loaded.pm = nil package.preload.pm = function() churn(50) return {v = i} end require('pm')",
       "package.loaded.pm.v"},
      {"a __newindex table", "NI.q = {v = i}", "NISINK.q.v"},
      {"a __newindex function", "NF.q = {v = i}", "old.nf.v"},
      {"a loaded chunk's environment", "SETENV({v = i})", "GETENV().v"},
      {"a closure", "do local c = {v = i} old.fn = function() return c end end", "old.fn().v"},
      {"a native closure", "old.it = string.gmatch('a b', '%a')", "(old.it() == 'a' and i or -1)"},
      {"Lua.set!", "hset({v = i})", "hgot.v"},
      {"a nested Lua.set!", "hsetn({v = i})", "old.deep.x.v"},
      {"Lua.set! of a map", "hmap(i)", "hm.a.b"},
      {"Lua.set! of a function that holds it", "hfun({v = i})", "hf().v"},
      {"put_private", "hpriv({v = i})", "hget().v"},
      {"a userdata value", "old.ud = hud({v = i})", "hunud(old.ud).v"},
      {"a store before a caught error", "pcall(function() old.e = {v = i} churn(20) error({}) end)", "old.e.v"},
      {"a callback that then fails", "pcall(hraise, {v = i})", "hr.v"},
      {"a nested eval! that raises", "pcall(hevalraise)", "(ner.v == 5 and i or -1)"},
      {"an error value", "local _, e = pcall(error, {v = i}) old.err = e", "old.err.v"}
    ]

    for {name, store, read} <- @stores, body <- [:main, :nested, :varargs] do
      test "survives, stored by #{name}, in a #{body} body" do
        for minor_after <- [1, 20] do
          lua = Lua.new(sandboxed: [], gc: :auto, gc_minor_after: minor_after, gc_major_pause: 100)
          {_, lua} = lua |> install_hosts() |> Lua.eval!(@prelude)

          loop =
            "for i = 1, 25 do old, old2 = OLD, old2 or {} #{unquote(store)} churn(30) " <>
              "local got = #{unquote(read)} if got ~= i then error('iteration ' .. i .. ' got ' .. tostring(got)) end end " <>
              "return 'fine'"

          assert {["fine"], _lua} = Lua.eval!(lua, "churn(60) " <> body(unquote(body), loop))
        end
      end
    end

    defp body(:main, loop), do: loop

    defp body(:nested, loop) do
      "local ok, e = pcall(function() local r table.sort({2, 1}, function() r = (function() #{loop} end)() " <>
        "return false end) return r end) if not ok then error(e) end return e"
    end

    defp body(:varargs, loop), do: "local function f(...) #{loop} end return f({}, {})"

    defp install_hosts(lua) do
      churn = fn lua ->
        {_, lua} = call(lua, :churn, [50])
        lua
      end

      hosts = [
        hset: fn [t], lua -> {[], churn.(Lua.set!(lua, [:hgot], t))} end,
        hsetn: fn [t], lua ->
          {[], lua |> Lua.set!([:old, :deep], %{}) |> Lua.set!([:old, :deep, :x], t) |> churn.()}
        end,
        hmap: fn [i], lua -> {[], churn.(Lua.set!(lua, [:hm], %{a: %{b: i}}))} end,
        hfun: fn [t], lua -> {[], churn.(Lua.set!(lua, [:hf], fn _ -> [t] end))} end,
        hpriv: fn [t], lua -> {[], churn.(Lua.put_private(lua, :p, {:deep, [t]}))} end,
        hget: fn _, lua ->
          {:deep, [t]} = Lua.get_private!(lua, :p)
          {[t], lua}
        end,
        hud: fn [t], lua ->
          {u, lua} = Lua.encode!(lua, {:userdata, %{host: [t]}})
          {[u], lua}
        end,
        hunud: fn [{:udref, id}], lua ->
          %{host: [t]} = lua.state.userdata[id]
          {[t], lua}
        end,
        hraise: fn [t], lua -> {:error, "no", churn.(Lua.set!(lua, [:hr], t))} end,
        hevalraise: fn _, lua -> Lua.eval!(lua, "ner = {v = 5} churn(50) error({})") end
      ]

      Enum.reduce(hosts, lua, fn {name, function}, lua -> Lua.set!(lua, [name], function) end)
    end
  end

  describe "a function or argument that only its own frame holds" do
    # The host reads the function with get!, which records no hold on it.
    @cases [
      {"current upvalues", "do local cap = {v = 5} G = function() G = nil #{@churn} return cap.v end end A = nil"},
      {"current varargs", "A = {v = 5} G = function(...) A = nil #{@churn} return (select(1, ...)).v end"},
      {"waiting upvalues",
       "function J() #{@churn} end do local cap = {v = 5} G = function() G = nil J() return cap.v end end A = nil"},
      {"waiting varargs",
       "function J() #{@churn} end A = {v = 5} G = function(...) A = nil J() return (select(1, ...)).v end"}
    ]

    for engine <- [:compiled, :interpreted], {name, source} <- @cases do
      test "#{engine}: keeps #{name}" do
        lua =
          Lua.set!(Lua.new(@eager), [:cb], fn _, lua ->
            {_, lua} = Lua.eval!(lua, chunk(unquote(source), unquote(engine)))
            f = Lua.get!(lua, [:G], decode: false)
            a = Lua.get!(lua, [:A], decode: false)
            {:ok, result, lua} = Lua.call_function(lua, f, [a])
            {result, lua}
          end)

        assert {[5], _lua} = Lua.eval!(lua, "return cb()")
      end
    end

    @erased [
      {"a __call function's argument",
       "g = function(...) #{@churn} return (select(2, ...)).v end local r = setmetatable({}, {__call = g})({v = 5}) return r"},
      {"an __index function",
       "local mt = {} do local cap = {v = 5} mt.__index = function() mt.__index = nil #{@churn} return cap.v end end return setmetatable({}, mt).x"},
      {"an iterator",
       "local r do local cap = {v = 5} local it it = function(_, c) it = nil if c then return end #{@churn} return cap.v end for x in it do r = x break end end return r"},
      {"unpacked arguments",
       "local g = function(...) #{@churn} return (select(2, ...)).v end local r = g(table.unpack({1, {v = 5}})) return r"}
    ]

    for engine <- [:compiled, :interpreted], {name, source} <- @erased do
      test "#{engine}: keeps #{name}" do
        assert {[5], _lua} = Lua.eval!(Lua.new(@eager), chunk(unquote(source), unquote(engine)))
      end
    end
  end

  describe "garbage made while a library function calls back" do
    @count 20_000

    @peaks [
      {"a plain loop", "for i = 1, #{@count} do local t = {} end return live()"},
      {"string.gsub",
       "local k, r = 0 string.gsub(string.rep('a', #{@count}), 'a', function(c) local t = {} k = k + 1 if k == #{@count} then r = live() end return c end) return r"},
      {"table.sort",
       "local s, r, k = {}, 0, 0 for i = 1, 2000 do s[i] = (i * 7919) % 2003 end table.sort(s, function(a, b) local t = {} k = k + 1 if k > 15000 then r = live() end return a < b end) return r"},
      {"a load reader",
       "local k, r = 0 load(function() local t = {} k = k + 1 if k == #{@count} then r = live() end if k <= #{@count} then return ' ' end end) return r"},
      {"userdata in a plain loop", "for i = 1, #{@count} do local u = mkud() end return live()"}
    ]

    for {name, source} <- @peaks do
      test "is freed: #{name}" do
        lua =
          [sandboxed: [], gc: :auto]
          |> Lua.new()
          |> with_live()
          |> Lua.set!([:mkud], fn _, lua ->
            {u, lua} = Lua.encode!(lua, {:userdata, 1})
            {[u], lua}
          end)

        assert {[live], _lua} = Lua.eval!(lua, unquote(source))
        assert live < 5_000
      end
    end

    # Each metamethod here allocates, and the loop around it neither allocates nor
    # calls a function.
    @metamethods [
      {"__index", "for i = 1, #{@count} do local x = p.k end"},
      {"__newindex", "for i = 1, #{@count} do p.k = i end"},
      {"__index by key", "for i = 1, #{@count} do local x = p[i] end"},
      {"__newindex by key", "for i = 1, #{@count} do p[i] = i end"},
      {"__add", "for i = 1, #{@count} do local x = p + 1 end"},
      {"__unm", "for i = 1, #{@count} do local x = -p end"},
      {"__eq", "for i = 1, #{@count} do local x = p == q end"},
      {"__lt", "for i = 1, #{@count} do local x = p < q end"},
      {"__le", "for i = 1, #{@count} do local x = p <= q end"},
      {"__len", "for i = 1, #{@count} do local x = #p end"},
      {"__concat", "for i = 1, #{@count} do local x = p .. 'a' end"}
    ]

    for engine <- [:compiled, :interpreted], {name, loop} <- @metamethods do
      test "#{engine}: is freed: #{name}" do
        source = """
        local function f() local t = {} return 1 end
        local mt = {__index = f, __newindex = f, __add = f, __unm = f, __eq = f, __lt = f, __le = f, __len = f,
                    __concat = f}
        local p, q = setmetatable({}, mt), setmetatable({}, mt)
        #{unquote(loop)}
        return live()
        """

        # Counted while the script runs: its end collects too.
        assert {[live], _lua} = Lua.eval!(with_live(Lua.new(gc: :auto)), chunk(source, unquote(engine)))
        assert live < 5_000
      end
    end
  end

  describe "what a library function gives back in return position" do
    # `return native()` hands its result on without putting it in a register, and
    # the loop calling the function does nothing else that would look.
    @helpers [
      {"a library function", "local function f() return table.pack(1) end"},
      {"a library function, through two functions",
       "local function g() return table.pack(1) end local function f() return g() end"}
    ]

    for engine <- [:compiled, :interpreted], {name, helper} <- @helpers do
      test "#{engine}: is freed: #{name}" do
        source = "#{unquote(helper)} for i = 1, 20000 do f() end return live()"

        assert {[live], _lua} = Lua.eval!(with_live(Lua.new(gc: :auto)), chunk(source, unquote(engine)))
        assert live < 5_000
      end
    end

    for engine <- [:compiled, :interpreted] do
      test "#{engine}: collects when the script asked for it" do
        source = """
        local function collect() return collectgarbage() end
        local function run()
          for i = 1, 100 do local t = {} end
          local before = live()
          collect()
          return before - live()
        end
        return run()
        """

        assert {[freed], _lua} = Lua.eval!(with_live(Lua.new(gc: :auto)), chunk(source, unquote(engine)))
        assert freed > 50
      end

      test "#{engine}: keeps what is returned" do
        source = """
        local function f(i) return table.pack(i) end
        local function g(i) return f(i) end
        local kept = {}
        for i = 1, 200 do kept[i] = g(i) end
        for i = 1, 200 do assert(kept[i][1] == i) end
        return g(7)[1]
        """

        assert {[7], _lua} = Lua.eval!(Lua.new(@eager), chunk(source, unquote(engine)))
      end
    end
  end

  describe "what a loop made before a loop inside it collected" do
    # The inner loop keeps what is older than it, so only the outer one can free
    # what a call leaves behind.
    @work "local function work() for j = 1, 1500 do local t = {} end end"

    @nestings [
      {"pcall", "#{@work} local function main() for i = 1, 1000 do pcall(work) end return live() end return main()"},
      {"a plain call", "#{@work} local function main() for i = 1, 1000 do work() end return live() end return main()"},
      {"string.gsub",
       "#{@work} local function main() for i = 1, 1000 do string.gsub('a', 'a', work) end return live() end return main()"},
      {"pcall inside pcall",
       "#{@work} local function mid() pcall(work) end local function main() for i = 1, 1000 do pcall(mid) end return live() end return main()"}
    ]

    for engine <- [:compiled, :interpreted], {name, source} <- @nestings do
      test "#{engine}: does not build up: #{name}" do
        source = chunk(unquote(source), unquote(engine))

        assert {[live], _lua} = Lua.eval!(with_live(Lua.new(gc: :auto)), source)
        assert live < 5_000
      end
    end
  end

  describe "what a loop made before a call that asks for a collection" do
    @asks [
      "collectgarbage()",
      "collectgarbage() collectgarbage()",
      "collectgarbage('step')"
    ]

    for engine <- [:compiled, :interpreted], ask <- @asks do
      test "#{engine}: does not build up: #{ask}" do
        source =
          chunk(
            "local function main() for i = 1, 4000 do local t = {} pcall(function() #{unquote(ask)} end) end " <>
              "return live() end return main()",
            unquote(engine)
          )

        assert {[live], _lua} = Lua.eval!(with_live(Lua.new(gc: :auto, gc_minor_after: 100)), source)
        assert live < 1_000
      end
    end
  end

  describe "what a loop made before a chunk its callback ran" do
    test "does not build up" do
      chunk = "for j = 1, 1500 do local t = {} end"

      lua =
        [gc: :auto]
        |> Lua.new()
        |> with_live()
        |> Lua.set!([:again], fn _args, lua ->
          {_, lua} = Lua.eval!(lua, chunk)
          {[], lua}
        end)

      source = "local function main() for i = 1, 500 do again() end return live() end return main()"

      assert {[live], _lua} = Lua.eval!(lua, source)
      assert live < 5_000
    end
  end

  describe "a step the host asks for" do
    test "makes the full collection that is due" do
      lua = Lua.new(gc: :auto, gc_minor_after: 1_000_000)
      {_, lua} = Lua.eval!(lua, "old = {} for i = 1, 200 do old[i] = {} end")
      lua = Lua.gc(lua, mode: :minor)
      {_, lua} = Lua.eval!(lua, "old = nil")
      lua = %{lua | state: %{lua.state | gc: %{lua.state.gc | major_at: 1}}}
      before = map_size(lua.state.tables)

      {_, lua} = Lua.call_function!(lua, [:collectgarbage], ["step"])

      assert map_size(lua.state.tables) <= before - 200
    end
  end

  describe "after a method lookup or an iterator call that allocates" do
    @allocating """
    local function alloc() local t = {} end
    local function method() return 1 end
    local p = setmetatable({}, {__index = function() alloc() return method end})
    local g = setmetatable({}, {__call = function() alloc() end})
    local once = setmetatable({}, {__call = function() alloc() return true end})
    """

    @loops [
      {"a method", "p:m()"},
      {"an iterator that ends at once", "for a in g do end"},
      {"an iterator left by break", "for a in once do break end"}
    ]

    for engine <- [:compiled, :interpreted], {name, body} <- @loops do
      test "#{engine}: the loop looks at collecting: #{name}" do
        source =
          "#{@allocating} local function main() for i = 1, 20000 do #{unquote(body)} end return live() end return main()"

        assert {[live], _lua} = Lua.eval!(with_live(Lua.new(gc: :auto)), chunk(source, unquote(engine)))
        assert live < 5_000
      end
    end
  end

  describe "how often a loop collects" do
    # Work that is not in the heap still has to be paid for by allocations, or a
    # collection costs far more than what made it due.
    @bulk 10_000

    for engine <- [:compiled, :interpreted] do
      test "#{engine}: counts the extra arguments of a waiting function" do
        source = """
        local s = {} for i = 1, #{@bulk} do s[i] = i end
        local function f(...) for i = 1, 20000 do local t = {} end return (...) end
        return f(table.unpack(s))
        """

        assert collections(Lua.new(gc: :auto, gc_minor_after: 100), chunk(source, unquote(engine))) < 20
      end
    end

    test "counts private values" do
      lua = Enum.reduce(1..@bulk, Lua.new(gc: :auto, gc_minor_after: 100), &Lua.put_private(&2, &1, &1))

      assert collections(lua, "for i = 1, 20000 do local t = {} end") < 20
    end
  end

  describe "a function that is called over and over" do
    # It allocates more than `minor_after` each time, and the heap it would have
    # to read is far bigger. Collecting on every call costs the two multiplied.
    @kept "local keep = {} for i = 1, 20000 do keep[i] = function() return i end end"
    @allocate "local function f() for i = 1, 1100 do local t = {} end end"

    @calls [
      {"directly", "f()"},
      {"through pcall", "pcall(f)"},
      {"as __index", "local x = proxy.missing"},
      {"from gsub", "string.gsub('a', 'a', f)"},
      {"from sort", "table.sort({2, 1}, function(a, b) f() return a < b end)"}
    ]

    for engine <- [:compiled, :interpreted], {name, call} <- @calls do
      test "#{engine}: #{name}, collects as often as what it allocates pays for" do
        source = """
        #{@kept}
        #{@allocate}
        local proxy = setmetatable({}, {__index = function() f() end})
        for j = 1, 200 do #{unquote(call)} end
        return live(), keep[1]
        """

        script = chunk(source, unquote(engine))
        lua = with_live(Lua.new(gc: :auto))

        assert collections(lua, script) < 40

        # And what the calls made is still freed.
        assert {[live, _], _lua} = Lua.eval!(lua, script)
        assert live < 100_000
      end
    end
  end

  describe "the cost of a check that is left due" do
    test "does not grow with how deep the calls are" do
      script = """
      for i = 1, 40 do local t = {} end
      local floor = math.floor
      local function down(n)
        if n == 0 then
          local s = 0
          for i = 1, 5000 do s = s + floor(i) end
          return s
        end
        local r = down(n - 1)
        return r
      end
      return down(5000)
      """

      # The first evaluation leaves young objects behind, too few to collect.
      [off, on] =
        for opts <- [[], [gc: :auto]] do
          {_, lua} = Lua.eval!(Lua.new(opts), "for i = 1, 970 do local t = {} end")
          script = chunk(script, :compiled)
          reductions(fn -> Lua.eval!(lua, script) end)
        end

      assert on < 3 * off
    end
  end

  describe "host data that collections have to read" do
    for engine <- [:compiled, :interpreted] do
      test "#{engine}: makes collections of a running loop rarer" do
        lua =
          Lua.set!(Lua.new(gc: :auto, gc_minor_after: 100), [:make], fn _, lua ->
            list = Enum.to_list(1..100_000)
            {[fn _ -> [length(list)] end], lua}
          end)

        source = "local f = make() for i = 1, 20000 do local t = {} end return f"

        assert collections(lua, chunk(source, unquote(engine))) < 20
      end
    end

    @payload Map.new(1..100_000, &{&1, &1})

    test "a minor collection does not read an old userdata payload again" do
      {userdata, lua} = Lua.encode!(Lua.new(), {:userdata, @payload})
      lua = lua |> Lua.set!([:u], userdata) |> Lua.gc()

      assert reductions(fn -> Lua.gc(lua, mode: :minor) end) < 50_000
    end

    test "a minor collection does not read old private values again" do
      lua = Lua.new() |> Lua.put_private(:big, @payload) |> Lua.gc()

      assert reductions(fn -> Lua.gc(lua, mode: :minor) end) < 50_000
    end

    test "a minor collection keeps what a private value put since refers to" do
      lua = Lua.gc(Lua.put_private(Lua.new(), :held, nil))
      {ref, lua} = Lua.encode!(lua, %{"v" => 1})
      lua = lua |> Lua.put_private(:held, ref) |> Lua.gc(mode: :minor) |> Lua.gc(mode: :minor)

      assert Lua.decode!(lua, Lua.get_private!(lua, :held)) == [{"v", 1}]
    end

    test "a value put again after being deleted is still kept" do
      lua = Lua.gc(Lua.new())
      {ref, lua} = Lua.encode!(lua, %{"v" => 1})

      lua =
        lua
        |> Lua.put_private(:held, ref)
        |> Lua.delete_private(:held)
        |> Lua.put_private(:held, ref)
        |> Lua.gc(mode: :minor)

      assert Lua.decode!(lua, Lua.get_private!(lua, :held)) == [{"v", 1}]
    end
  end

  describe "where a running script is checked" do
    # A recursion on its way down passes no loop's end and returns from nothing,
    # so only the check after what allocates can collect.
    @allocations [
      {"a closure is made", "", "local v = n local f = function() return v end"},
      {"a __newindex function returns", "local proxy = setmetatable({}, {__newindex = function() local t = {} end})",
       "proxy.x = n"},
      {"a __newindex function of a local table returns",
       "local proxy = setmetatable({}, {__newindex = function() local t = {} end})", "local target = proxy target.x = n"},
      {"a __index function returns", "local proxy = setmetatable({}, {__index = function() local t = {} end})",
       "local x = proxy.x"}
    ]

    for engine <- [:compiled, :interpreted], {name, setup, body} <- @allocations do
      test "#{engine}: after #{name}" do
        source = """
        #{unquote(setup)}
        local function down(n)
          if n == 0 then return 0 end
          #{String.duplicate("do " <> unquote(body) <> " end\n", 100)}
          local r = down(n - 1)
          return r
        end
        return down(200)
        """

        assert collections(Lua.new(gc: :auto), chunk(source, unquote(engine))) > 5
      end
    end

    test "interpreted code that calls compiled code keeps its own check" do
      chunk = chunk("local function f() local t = {} end for i = 1, 20000 do f() end", :compiled)
      chunk = %{chunk | prototype: %{chunk.prototype | bytecode: nil}}

      assert collections(Lua.new(gc: :auto), chunk) > 0
    end

    test "a step the host asks for is made when the call ends" do
      {_, lua} = Lua.call_function!(Lua.new(gc: :auto), [:collectgarbage], ["step"])

      assert lua.state.gc.requested == nil
    end

    test "full collections of a loop that cannot free the heap stay rare" do
      {[f], lua} =
        Lua.eval!(Lua.new(gc: :auto), "return function(data) for i = 1, 200000 do local t = {} end return #data end",
          decode: false
        )

      {data, lua} = Lua.encode!(lua, Enum.map(1..20_000, &%{"v" => &1}))
      handler = make_ref()
      :telemetry.attach(handler, [:lua, :gc, :stop], &__MODULE__.count_major/4, self())
      Lua.call_function!(lua, f, [data])
      :telemetry.detach(handler)

      {:messages, messages} = Process.info(self(), :messages)
      assert Enum.count(messages, &(&1 == :major)) < 5
    end
  end

  # `t.f` is gone once the function runs, so only the call holds it, in a
  # register of its caller. It returns straight from that call, which a tail
  # call that dropped the caller's frame would have to keep in mind.
  describe "a function that only its running call holds" do
    for engine <- [:compiled, :interpreted] do
      test "#{engine}: keeps its upvalues and its extra arguments" do
        source = """
        local t = {}
        local function set()
          local secret = {v = 2}
          t.f = function(...)
            t.f = nil
            for i = 1, 20 do local x = {} end
            collectgarbage()
            local arg = ...
            return secret.v + arg.v
          end
        end
        local function call() return t.f({v = 3}) end
        set()
        return call()
        """

        assert {[5], _lua} = Lua.eval!(Lua.new(gc: :auto, gc_minor_after: 10), chunk(source, unquote(engine)))
      end
    end
  end

  defp hand_back(:kept_state, agent, _make, _args, lua), do: {[1], Agent.get_and_update(agent, &{&1 || lua, &1 || lua})}

  defp hand_back(returns, _agent, make, _args, lua) do
    {[table], _dropped} = Lua.eval!(lua, make, decode: false)

    case returns do
      :earlier_state -> {[Lua.unwrap(table)], lua}
      :values_only -> [Lua.unwrap(table)]
    end
  end

  describe "a callback that hands back something other than the state it was given" do
    @make "return {v = 'result'}"

    # An older state reuses the ids made since. That is wrong of the callback, with
    # or without collection, and collecting must not make it any different.
    for returns <- [:kept_state, :earlier_state, :values_only] do
      test "gives the same answer with and without collection: #{returns}" do
        run = fn options ->
          {:ok, agent} = Agent.start_link(fn -> nil end)

          callback = &hand_back(unquote(returns), agent, @make, &1, &2)

          lua = Lua.set!(Lua.new([sandboxed: []] ++ options), [:cb], callback)

          source =
            "local got = cb() local mine = {v = 'mine'} cb() local other = {v = 'other'} return mine.v, mine == other"

          {result, _lua} = Lua.eval!(lua, source)
          result
        end

        assert run.(@eager) == run.([])
      end
    end

    test "a fork of the state it was given" do
      lua =
        Lua.set!(sandbox_off(), [:cb], fn _, lua ->
          {[t], _fork} = Lua.eval!(lua, "return {v = 'first'}", decode: false)
          {[_], lua} = Lua.eval!(lua, "return {v = 'second'}", decode: false)
          # The other state gave the same id to its own table.
          {[Lua.decode!(lua, Lua.unwrap(t)) == [{"v", "second"}]], lua}
        end)

      assert {[true], _lua} = Lua.eval!(lua, "return cb()")
    end

    test "an exception that is not a Lua error, caught by the script" do
      lua =
        Lua.set!(sandbox_off(), [:cb], fn _, lua ->
          {_, _lua} = Lua.eval!(lua, "kept = {v = 1}")
          raise "boom"
        end)

      source = "local mine = {v = 'mine'} local ok = pcall(cb) local other = {} return mine.v, ok, kept == nil"

      assert {["mine", false, true], _lua} = Lua.eval!(lua, source)
    end

    defp sandbox_off, do: Lua.new([sandboxed: []] ++ @eager)
  end

  describe "what collecting does not change" do
    @allocate "local k = {} for i = 1, 100000 do local t = {i} if i % 7 == 0 then k[#k + 1] = t end end K = k"

    test "where the instruction budget stops a script" do
      for engine <- [:compiled, :interpreted] do
        source = "function alloc() #{@allocate} end"

        [off, on] =
          for options <- [[], @eager] do
            {_, lua} = Lua.eval!(Lua.new([max_instructions: 20_000] ++ options), chunk(source, engine))
            assert {:error, error, lua} = Lua.call_function(lua, [:alloc], [])
            {Exception.message(error), lua.state.instruction_count, lua.state.next_id}
          end

        assert off == on
      end
    end

    test "the ids one program gets and the tables it leaves" do
      run = fn ->
        {_, lua} = Lua.eval!(Lua.new(@eager), @allocate)
        {lua.state.next_id, lua.state.tables |> Map.keys() |> Enum.sort()}
      end

      assert run.() == run.()
    end
  end

  describe "a string.gmatch iterator" do
    test "that was collected raises when the host calls it" do
      test = self()

      lua =
        Lua.set!(Lua.new(@eager), [:hold], fn [it], lua ->
          send(test, {:iterator, it})
          {[], lua}
        end)

      {_, lua} = Lua.eval!(lua, "hold(string.gmatch('a b c', '%a')) #{@churn}")
      assert_received {:iterator, it}

      assert_raise Lua.RuntimeException, ~r/captured variables are not in this Lua state/, fn ->
        Lua.call_function!(lua, it, [])
      end
    end

    test "that is exhausted keeps returning nothing" do
      source = """
      local it = string.gmatch('a', '%a')
      local a = it()
      #{@churn}
      local b = it()
      #{@churn}
      return a, b, it()
      """

      assert {["a", nil, nil], _lua} = Lua.eval!(Lua.new(@eager), source)
    end
  end

  describe "a collection of a state that has open variables" do
    # The public API never collects such a state: between calls there are no open
    # variables, and inside a callback everything older than it is kept.
    for mode <- [:minor, :major] do
      test "keeps them, in a #{mode} collection" do
        {id, state} = State.alloc_cell(Lua.new().state, :value)
        state = %{state | open_upvalues: %{0 => id}}

        assert %{^id => :value} = GC.collect(state, [], unquote(mode)).upvalue_cells
        refute is_map_key(GC.collect(%{state | open_upvalues: %{}}, [], unquote(mode)).upvalue_cells, id)
      end
    end
  end

  defp with_live(lua) do
    Lua.set!(lua, [:live], fn _, lua -> {[map_size(lua.state.tables) + map_size(lua.state.userdata)], lua} end)
  end

  defp call(lua, name, args \\ []) do
    {:ok, result, lua} = Lua.call_function(lua, [name], args)
    {result, lua}
  end

  # How many collections running `script` on `lua` made. Handlers run in the
  # process that emits, and other tests collect at the same time.
  defp collections(lua, script) do
    handler = make_ref()

    :telemetry.attach(handler, [:lua, :gc, :stop], &__MODULE__.count_collection/4, self())

    try do
      Lua.eval!(lua, script)
    after
      :telemetry.detach(handler)
    end

    {:messages, messages} = Process.info(self(), :messages)
    Enum.count(messages, &(&1 == :collected))
  end

  def count_major(_event, _measurements, %{mode: mode}, test) do
    if self() == test and mode == :major, do: send(test, :major)
  end

  defp reductions(fun) do
    {:reductions, before} = Process.info(self(), :reductions)
    fun.()
    {:reductions, now} = Process.info(self(), :reductions)
    now - before
  end

  def count_collection(_event, _measurements, _metadata, test) do
    if self() == test, do: send(test, :collected)
  end

  defp chunk(source, :compiled) do
    {:ok, chunk} = Lua.parse_chunk(source)
    chunk
  end

  defp chunk(source, :interpreted) do
    chunk = chunk(source, :compiled)
    %{chunk | prototype: without_bytecode(chunk.prototype)}
  end

  defp without_bytecode(prototype) do
    %{prototype | bytecode: nil, prototypes: Enum.map(prototype.prototypes, &without_bytecode/1)}
  end
end
