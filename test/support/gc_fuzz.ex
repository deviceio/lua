defmodule Lua.GCFuzz do
  @moduledoc """
  Programs built from a grammar, to compare a run with no collection against a
  run that collects while the script runs. `compare/1` takes a seed: the same
  seed gives the same programs, engines, budget and pacing.

  Each program is a function called with `Lua.call_function/3`, so that the state
  after an error is compared too. Some functions are interpreted and the rest
  compiled. The callbacks call back into Lua, throw a call away, run one twice
  from the same state, and collect by hand.
  """

  alias Lua.GCCheck

  @prelude """
  log = {}
  old1, old2, old3 = {}, {}, {}
  function note(x)
    local s
    if type(x) == "table" then
      s = "t" .. tostring(rawget(x, "v"))
      local f, g = rawget(x, "f"), rawget(x, 1)
      if type(f) == "table" then s = s .. "/" .. tostring(rawget(f, "v")) end
      if type(g) == "table" then s = s .. "#" .. tostring(rawget(g, "v")) end
    else s = tostring(type(x) == "function" or x) end
    log[#log + 1] = s
  end
  function id(...) local j = {} return ... end
  function snd(a, b) local j = {{}} return b end
  function fst(a, ...) local j = {{}} for i = 1, 3 do local z = {} end return a end
  MT = {}
  function M(x) if getmetatable(x) == nil then setmetatable(x, MT) end return x end
  local function op(p, q) local j = {{}} local r = {v = ((type(p) == "table" and rawget(p, "v") or 1) + (type(q) == "table" and rawget(q, "v") or 2)) % 97, f = p} j = nil return M(r) end
  for _, n in ipairs{"add", "sub", "mul", "div", "mod", "idiv", "band", "bor", "bxor", "shl", "shr", "pow", "concat"} do MT["__" .. n] = op end
  MT.__unm = function(p) local j = {} return M{v = p.v, f = p} end
  MT.__bnot = MT.__unm
  MT.__lt = function(p, q) local j = {{}, {}} return (rawget(p, "v") or 0) < (rawget(q, "v") or 0) end
  MT.__le = function(p, q) local j = {{}, {}} return (rawget(p, "v") or 0) <= (rawget(q, "v") or 0) end
  MT.__eq = function(p, q) local j = {{}} return rawget(p, "v") == rawget(q, "v") end
  MT.__len = function(p) local j = {{}} return 3 end
  MT.__call = function(self, ...) local j = {{}} return M{v = 9, f = self, ...} end
  MT.__index = function(t, k) local j = {{}} if k == "zz" then return M{v = 11, f = t} end end
  MT.__tostring = function(t) local j = {{}} return "o" .. tostring(rawget(t, "v")) end
  function lin(o) return o end
  """

  def r(n), do: :rand.uniform(n)
  def pick(l), do: Enum.at(l, r(length(l)) - 1)
  def n, do: r(90)
  def var(sc), do: pick(sc ++ ["old1", "old2", "old3"])

  def fresh,
    do:
      (
        k = Process.get(:k, 0)
        Process.put(:k, k + 1)
        "x#{k}"
      )

  def key, do: pick([".f", ".g", "[1]", "[2]", "[3]", "[1.5]", "[true]"])

  # an expression that is always a table
  def e(sc, d) when d <= 0, do: pick([&"{v = #{&1}}", &"M{v = #{&1}}", fn _ -> "lin(#{var(sc)})" end]).(n())

  def e(sc, d) do
    s = fn -> e(sc, d - 1) end

    case r(38) do
      x when x <= 4 ->
        var(sc)

      x when x <= 6 ->
        "{v = #{n()}, f = #{s.()}, #{s.()}}"

      7 ->
        "{#{s.()}, #{s.()}, id(#{s.()}, #{s.()})}"

      8 ->
        "id(#{s.()})"

      9 ->
        "snd(#{s.()}, #{s.()})"

      10 ->
        "fst(#{s.()}, #{s.()}, #{s.()})"

      11 ->
        "(function(...) local a, b = ... junk() return #{pick(["a", "b or a", "(select(1, ...))", "(select(-1, ...))"])} end)(#{s.()}, #{s.()})"

      x when x in 12..14 ->
        "(M(#{s.()}) #{pick(~w(+ - * / % // & | ~ << >> ^ ..))} M(#{s.()}))"

      15 ->
        "(#{pick(~w(- ~))}M(#{s.()}))"

      16 ->
        "M(#{s.()})(#{s.()}, #{s.()})"

      17 ->
        "(M({v = #{n()}}).zz)"

      18 ->
        "(select(2, pcall(error, #{s.()})))"

      19 ->
        "(select(2, xpcall(function() local a = #{s.()} error({v = #{n()}, f = a}) end, function(err) junk() return {v = 4, f = err} end)))"

      20 ->
        "hcall(function() local a = #{s.()} junk() return a end)"

      21 ->
        "htwo(function() return #{s.()} end, function() junk() return #{s.()} end)"

      22 ->
        "table.pack(#{s.()}, #{s.()})"

      23 ->
        "(table.unpack({#{s.()}, #{s.()}}))"

      24 ->
        "(#{s.()} and #{s.()} or #{s.()})"

      25 ->
        "(#{var(sc)}#{key()} or #{s.()})"

      26 ->
        "heval(#{s.()})"

      27 ->
        "henc(#{n()})"

      28 ->
        "gs(#{s.()})"

      29 ->
        "srt({#{s.()}, #{s.()}, #{s.()}, #{s.()}, #{s.()}})"

      30 ->
        "load('local a, b = ... junk() return {v = 3, f = a, b}')(#{s.()}, #{s.()})"

      31 ->
        "({pcall(pcall, function(...) local a = {...} junk() error(a) end, #{s.()})})"

      32 ->
        "setmetatable({v = #{n()}}, {__index = #{s.()}})"

      33 ->
        "({#{s.()}, m = function(self, a, b) junk() self[2] = b return a end}):m(#{s.()}, #{s.()})"

      34 ->
        "rec(#{r(5)}, #{s.()})"

      35 ->
        "ldr(#{s.()})"

      36 ->
        "(next({[#{s.()}] = 1}))"

      37 ->
        "msort(#{s.()}, #{s.()})"

      38 ->
        "herr(#{s.()})"
    end
  end

  def block(sc, d, k) do
    {out, _} = Enum.map_reduce(1..k, sc, fn _, sc -> st(sc, d) end)
    Enum.join(out, "\n")
  end

  # {source, scope afterwards}
  def st(sc, d) do
    ex = fn -> e(sc, r(3) - 1) end
    v = var(sc)
    keep = fn s -> {s, sc} end
    sub = fn sc2 -> block(sc2, d - 1, r(3)) end

    case r(if(d > 0, do: 46, else: 25)) do
      46 ->
        keep.("hgc()")

      25 when d <= 0 ->
        keep.("hgc()")

      43 ->
        keep.("hdrop(function()\n#{sub.(sc)}\nreturn #{ex.()} end)")

      44 ->
        keep.("note(hfork(function()\n#{sub.(sc)}\nreturn #{ex.()} end))")

      45 ->
        keep.("note(pcall(hthrow, function()\n#{sub.(sc)}\nreturn #{ex.()} end))")

      x when x <= 4 ->
        a = fresh()
        {"local #{a} = #{ex.()}", if(length(sc) < 60, do: [a | sc], else: sc)}

      5 ->
        a = fresh()
        b = fresh()
        {"local #{a}, #{b} = #{ex.()}, #{ex.()}", if(length(sc) < 60, do: [a, b | sc], else: sc)}

      x when x <= 7 ->
        keep.("#{v} = #{ex.()}")

      8 ->
        keep.("#{v}, #{var(sc)} = #{ex.()}, #{ex.()}")

      x when x <= 11 ->
        keep.("rawset(#{v}, #{pick(["'f'", "'g'", 1, 2, 3, "1.5", "math.huge", "-math.huge"])}, #{ex.()})")

      x when x <= 13 ->
        keep.("#{v}#{key()} = #{ex.()}")

      14 ->
        keep.("#{v}[#{ex.()}] = #{ex.()}")

      15 ->
        keep.("table.insert(#{v}, #{pick(["1, ", ""])}#{ex.()})")

      16 ->
        keep.(
          "setmetatable(#{v}, #{pick(["MT", "{__index = #{ex.()}}", "{__newindex = #{ex.()}}", "{__newindex = function(t, k, x) junk() rawset(t, k, x) end}", "nil"])})"
        )

      17 ->
        keep.("#{v}#{key()} = nil")

      18 ->
        keep.("junk()")

      x when x <= 21 ->
        keep.("note(#{ex.()})")

      22 ->
        keep.("hset(#{ex.()}) note(gkept)")

      23 ->
        keep.("package.loaded.m = #{ex.()} note(require('m'))")

      24 ->
        keep.(
          "note(tostring(M(#{ex.()})) .. tostring(M(#{ex.()}) #{pick(~w(< <= == ~= > >=))} M(#{ex.()})) .. #M(#{ex.()}))"
        )

      x when x <= 27 ->
        keep.("do\n#{sub.(sc)}\nend")

      28 ->
        keep.("for i = 1, #{r(4)} do\n#{sub.(sc)}\nend")

      29 ->
        a = fresh()
        keep.("for _, #{a} in ipairs({#{ex.()}, #{ex.()}}) do\n#{sub.([a | sc])}\nend")

      30 ->
        a = fresh()
        keep.("for #{a} in iter(#{ex.()}, #{r(3)}) do\n#{sub.([a | sc])}\nend")

      31 ->
        a = fresh()

        keep.(
          "do local #{a}n = 0 while #{a}n < #{r(3)} do #{a}n = #{a}n + 1 local #{a} = #{ex.()}\n#{sub.([a | sc])}\nend end"
        )

      32 ->
        a = fresh()

        keep.(
          "do local #{a}n = 0 repeat #{a}n = #{a}n + 1 local #{a} = #{ex.()}\n#{sub.([a | sc])}\nuntil #{a}n > 1 or not #{a} end"
        )

      33 ->
        keep.("if (#{ex.()}).v == #{n()} then\n#{sub.(sc)}\nelse\n#{sub.(sc)}\nend")

      x when x in 34..36 ->
        f = fresh()
        a = fresh()

        {"local #{f}f = function(#{a}, ...)\n#{sub.([a | sc])}\nreturn #{e([a | sc], 1)} end local #{f} = #{f}f(#{ex.()}, #{ex.()}) #{pick(["note(#{f}f(#{ex.()}))", "rawset(#{v}, 'fn', #{f}f)", "#{f}f = nil", "debug.setupvalue(#{f}f, 2, #{ex.()})"])}",
         [f | sc]}

      37 ->
        keep.("do local ok, er = pcall(function()\n#{sub.(sc)}\nerror(#{ex.()}) end) note(er) end")

      38 ->
        keep.("do local ok, er = pcall(function()\n#{sub.(sc)}\nlocal z = nil; z.x = 1 end) note(ok) end")

      39 ->
        keep.("note((#{v}.fn or fst)(#{ex.()}, #{ex.()}))")

      40 ->
        keep.("hcall(function()\n#{sub.(sc)}\nreturn #{ex.()} end)")

      41 ->
        keep.("do local ok, er = pcall(hcall, function()\n#{sub.(sc)}\nerror(#{ex.()}) end) note(er) end")

      42 ->
        keep.("do for k, val in pairs(#{v}) do if type(val) == 'table' then note(val) #{v}[k] = nil end junk() end end")
    end
  end

  @lib """
  function junk() for i = 1, 4 do local a = {{}} local f = function() return a end end end
  function iter(o, n) local i = 0 return function() i = i + 1 junk() if i <= n then return {v = i, f = o} end end end
  function rec(n, o) local mine = {v = n, f = o} local get = function() return mine end if n == 0 then return mine end local b = rec(n - 1, {v = n}) mine = {v = n, f = b} junk() return get() end
  function gs(o) local got local t = setmetatable({}, {__index = function(_, k) junk() got = got or {v = 6, f = o} return k end}) string.gsub("a b", "%a", t) local s = string.gsub("c d", "%a", function(c) local m = {v = c, f = o} junk() return m.v .. c end) for w in string.gmatch("p q", "%a") do junk() s = s .. w end return {v = s, f = got} end
  function srt(t) local c = 0 for i = 1, #t do t[i] = {v = (rawget(t[i], "v") == nil or type(rawget(t[i], "v")) ~= "number") and i or rawget(t[i], "v"), f = t[i]} end table.sort(t, function(a, b) c = c + 1 if c == 2 then for i = 1, 5 do t[i] = nil end end junk() return a.v < b.v end) return t end
  function msort(a, b) local real = {{v = 3, f = a}, {v = 1, f = b}, {v = 2}} local p = setmetatable({}, {__index = function(_, i) junk() local x = real[i] real[i] = nil return x end, __newindex = function(_, i, x) junk() real[i] = x end, __len = function() return 3 end}) table.sort(p, function(x, y) junk() return x.v < y.v end) return {v = 1, f = real[1], real[2]} end
  function ldr(o) local i = 0 local parts = {"local a = ... ", "junk() ", "return {v = 8, f = a, up}"} local f = load(function() i = i + 1 junk() local p = {parts[i]} return p[1] end, "c", "t", setmetatable({up = {v = 12, f = o}}, {__index = _G})) junk() return f(o) end
  function hhandler(x) local y = {v = 5, f = x} x = nil junk() return y end
  """

  defmodule Host do
    @moduledoc false
    def install(lua) do
      ok = fn lua, f, args ->
        {:ok, r, lua} = Lua.call_function(lua, f, args)
        {r, lua}
      end

      junk = fn lua ->
        {_, lua} = ok.(lua, [:junk], [])
        lua
      end

      fns = %{
        hgc: fn _, lua ->
          {[], Lua.gc(lua, mode: Enum.at([:auto, :minor, :major], rem(lua.state.instruction_count, 3)))}
        end,
        hcall: fn [f], lua ->
          case Lua.call_function(lua, f, []) do
            {:ok, [x | _], lua} -> {[x], junk.(junk.(lua))}
            {:ok, [], lua} -> {[nil], lua}
            {:error, e, lua} -> {:error, e.value, junk_unless_table(e, lua, junk)}
          end
        end,
        htwo: fn [f, g], lua ->
          {[a | _], lua} = ok.(lua, f, [])
          {[b | _], lua} = ok.(lua, g, [])
          {[c], lua} = ok.(lua, [:hhandler], [a])
          lua = junk.(lua)
          {[c, a, b], lua}
        end,
        heval: fn [x], lua ->
          lua = Lua.put_private(lua, :x, x)
          {[y], lua} = Lua.eval!(lua, "local a = {v = 21} junk() return {v = 22, f = a}", decode: false)
          {[Lua.unwrap(y)], lua}
        end,
        hdrop: fn [f], lua ->
          _ = Lua.call_function(lua, f, [])
          {[1], lua}
        end,
        hfork: fn [f], lua ->
          _ = Lua.call_function(lua, f, [])

          case Lua.call_function(lua, f, []) do
            {:ok, [x | _], lua} -> {[x], lua}
            {_, _, lua} -> {[1], lua}
          end
        end,
        hthrow: fn [f], lua ->
          _ = Lua.call_function(lua, f, [])
          raise "host"
        end,
        henc: fn [n], lua ->
          {t, lua} = Lua.encode!(lua, %{"v" => n, "f" => %{"v" => n + 1}})
          {[t], lua}
        end,
        hset: fn [x], lua ->
          lua = Lua.set!(lua, [:gkept], x)
          {[], junk.(lua)}
        end,
        herr: fn [x], lua ->
          {:ok, [false, y], lua} =
            Lua.call_function(lua, [:pcall], [lua |> Lua.get!([:error], decode: false) |> Lua.unwrap(), x])

          {[y], junk.(lua)}
        end
      }

      Enum.reduce(fns, lua, fn {k, f}, lua -> Lua.set!(lua, [k], f) end)
    end

    defp junk_unless_table(%{value: v}, lua, _) when is_tuple(v), do: lua
    defp junk_unless_table(_, lua, junk), do: junk.(lua)
  end

  def fresh_lua(opts), do: elem(Lua.eval!(Host.install(Lua.new([sandboxed: []] ++ opts)), @prelude <> @lib), 1)

  def strip(m) when is_binary(m), do: Regex.replace(~r/0x[0-9a-f]+/, m, "0x")

  def run(lua, chunk) do
    {[f], lua} = Lua.eval!(lua, chunk)

    case Lua.call_function(lua, f, []) do
      {:ok, r, l} -> {{:ok, r, l.state.instruction_count}, l}
      {:error, e, l} -> {{:error, strip(Exception.message(e)), l.state.instruction_count}, l}
    end
  end

  @doc """
  Runs the programs of `seed` both ways. Returns `:ok`, or a description of the
  first difference.
  """
  def compare(seed) do
    :rand.seed(:exsss, {seed, 161_803, 7})
    Process.put(:k, 0)

    sources = for _ <- 1..r(4), do: "return function()\n" <> block([], 3, 3 + r(6)) <> "\nreturn #log end"

    budget =
      pick([
        [],
        [max_instructions: 100_000],
        [max_instructions: 300 + r(5000)],
        [max_instructions: 300 + r(1000), max_call_depth: 5 + r(20)]
      ])

    collecting = [gc: :auto, gc_minor_after: pick([1, 1, 2, 5, 50]), gc_major_pause: 100] ++ budget
    salt = r(1000)

    chunks =
      Enum.map(sources, fn source ->
        {:ok, chunk} = Lua.parse_chunk(source)
        if rem(seed, 2) == 0, do: %{chunk | prototype: mix_engines(chunk.prototype, salt, [])}, else: chunk
      end)

    states = {fresh_lua(budget), fresh_lua(collecting)}

    sources
    |> Enum.zip(chunks)
    |> Enum.reduce_while(states, fn {source, chunk}, {plain, collected} ->
      {expected, plain} = run(plain, chunk)
      {actual, collected} = run(collected, chunk)

      with true <- expected == actual,
           :ok <- GCCheck.invariant!(collected.state),
           true <- GCCheck.canonical(plain.state, [], Host) == GCCheck.canonical(collected.state, [], Host) do
        {:cont, {plain, collected}}
      else
        _ ->
          {:halt, {:different, %{seed: seed, options: collecting, source: source, expected: expected, actual: actual}}}
      end
    end)
    |> case do
      {:different, _} = different -> different
      {_, _} -> :ok
    end
  end

  # Interprets about a third of the functions, chosen by their place in the chunk.
  defp mix_engines(prototype, salt, path) do
    prototypes =
      prototype.prototypes |> Enum.with_index() |> Enum.map(fn {p, i} -> mix_engines(p, salt, [i | path]) end)

    prototype = %{prototype | prototypes: prototypes}
    if rem(:erlang.phash2({salt, path}), 3) == 0, do: %{prototype | bytecode: nil}, else: prototype
  end
end
