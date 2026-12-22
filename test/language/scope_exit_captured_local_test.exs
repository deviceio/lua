defmodule Lua.Language.ScopeExitCapturedLocalTest do
  @moduledoc """
  When a scope ends, a closure keeps the captured local and the register is
  free for the next local (Lua 5.3 §3.3.4, §3.3.5, §3.5). Every way out of a
  scope must therefore detach the closure's cell from the register, or a later
  local in the same register shares it.

  Each case runs on the bytecode dispatcher and on the interpreter.
  """
  use ExUnit.Case, async: true

  alias Lua.Compiler.Prototype

  # `x` and `y` take the registers the ended scope used. A stale cell there
  # shows up either as a wrong read of `x`/`y`, or as a write to them changing
  # what the old closures return.
  @reuse """
  local x, y = 10, 20
  local out = {}
  for n = 1, 2 do
    x = x + 1
    y = y + 1
    out[n] = x .. "/" .. y
    do local x, y = 0, 0; local g = function() return x, y end end
  end
  local h = function() return x .. "/" .. y end
  """

  @cases [
    # A loop variable's cell after the loop ends.
    {"numeric for, later loop reads and writes a new local",
     """
     local fns, out = {}, {}
     for i = 1, 2 do fns[i] = function() return i end end
     local x = 10
     for n = 1, 2 do
       x = x + 1
       out[n] = x
       fns[n + 2] = function() return n + x end
     end
     return out[1], out[2]
     """, [11, 12]},
    {"numeric for, new local shadowed and captured in a later loop",
     """
     local fns = {}
     for i = 1, 2 do fns[i] = function() return i end end
     local total = 100
     local seen = {}
     for n = 1, 2 do
       seen[n] = total
       do local total = n; fns[n] = function() return total end end
     end
     return seen[1], seen[2]
     """, [100, 100]},
    {"numeric for, a write to a new local leaves the old closure alone",
     """
     local fns = {}
     for i = 1, 2 do fns[i] = function() return i end end
     local x = 10
     for n = 1, 2 do
       x = x + 100
       do local x = 0; local g = function() return x end end
     end
     return fns[2]()
     """, [2]},
    {"numeric for, a new closure captures the new local",
     """
     local fns = {}
     for i = 1, 2 do fns[i] = function() return i end end
     local x = 10
     local g = function() return x end
     return g(), x
     """, [10, 10]},
    {"break out of while with a captured body local",
     """
     local f
     while true do local a = 1; f = function() return a end; break end
     local x = 10
     local out = {}
     for i = 1, 2 do
       out[i] = x
       do local x = 0; local g = function() return x end end
     end
     return out[1], out[2]
     """, [10, 10]},
    {"break out of while, a write to a new local leaves the old closure alone",
     """
     local f
     while true do local a = 1; f = function() return a end; break end
     local x = 10
     for i = 1, 2 do
       x = x + 100
       do local x = 0; local g = function() return x end end
     end
     return f()
     """, [1]},
    {"break out of generic for, new locals of another type",
     """
     local handler
     for _, name in ipairs({"a", "b", "c"}) do
       if name == "b" then handler = function() return name end break end
     end
     local count, total = 0, 100
     local seen = {}
     for i = 1, 3 do
       total = total + i
       seen[i] = total
       local cbs = {}
       for j = 1, 2 do local total = j; cbs[j] = function() return total end end
     end
     return seen[1], seen[2], seen[3], handler()
     """, [101, 103, 106, "b"]},

    # Every scope exit, followed by the same register reuse.
    {"numeric for",
     """
     local fs = {}
     for i = 1, 3 do local a = i * 2; fs[i] = function() return i + a end end
     #{@reuse}
     return out[1], out[2], h(), fs[1](), fs[2](), fs[3]()
     """, ["11/21", "12/22", "12/22", 3, 6, 9]},
    {"numeric for counting down by a float step",
     """
     local fs = {}
     for i = 2, 1, -0.5 do fs[#fs + 1] = function() return i end end
     #{@reuse}
     return out[1], out[2], h(), fs[1](), fs[2](), fs[3]()
     """, ["11/21", "12/22", "12/22", 2.0, 1.5, 1.0]},
    {"generic for, all loop variables captured",
     """
     local fs = {}
     for k, v in ipairs({"a", "b"}) do fs[k] = function() return k .. v end end
     #{@reuse}
     return out[1], out[2], h(), fs[1](), fs[2]()
     """, ["11/21", "12/22", "12/22", "1a", "2b"]},
    {"generic for, only the second loop variable captured",
     """
     local fs = {}
     for k, v in ipairs({"a", "b"}) do fs[k] = function() return v end end
     #{@reuse}
     return out[1], out[2], h(), fs[1](), fs[2]()
     """, ["11/21", "12/22", "12/22", "a", "b"]},
    {"while",
     """
     local fs, n = {}, 0
     while n < 2 do n = n + 1; local a = n; fs[n] = function() return a end end
     #{@reuse}
     return out[1], out[2], h(), fs[1](), fs[2]()
     """, ["11/21", "12/22", "12/22", 1, 2]},
    {"repeat",
     """
     local fs, n = {}, 0
     repeat n = n + 1; local a = n; fs[n] = function() return a end until n == 2
     #{@reuse}
     return out[1], out[2], h(), fs[1](), fs[2]()
     """, ["11/21", "12/22", "12/22", 1, 2]},
    {"repeat with the captured local in the until condition",
     """
     local fs = {}
     repeat
       local a = #fs + 1
       fs[a] = function() a = a + 10; return a end
     until fs[a]() + a == 24
     #{@reuse}
     return out[1], out[2], h(), fs[1](), fs[2]()
     """, ["11/21", "12/22", "12/22", 21, 22]},
    {"repeat with a closure created in the until condition",
     """
     local fs, n = {}, 0
     repeat
       n = n + 1
       local a = n
     until (function() fs[n] = function() return a end; return a == 2 end)()
     #{@reuse}
     return out[1], out[2], h(), fs[1](), fs[2]()
     """, ["11/21", "12/22", "12/22", 1, 2]},
    {"break out of numeric for",
     """
     local fs = {}
     for i = 1, 5 do
       local a = i
       fs[i] = function() return i + a end
       if i == 2 then break end
     end
     #{@reuse}
     return out[1], out[2], h(), fs[1](), fs[2]()
     """, ["11/21", "12/22", "12/22", 2, 4]},
    {"break out of generic for",
     """
     local fs = {}
     for k, v in ipairs({"a", "b", "c"}) do
       local a = v
       fs[k] = function() return k .. a end
       if k == 2 then break end
     end
     #{@reuse}
     return out[1], out[2], h(), fs[1](), fs[2]()
     """, ["11/21", "12/22", "12/22", "1a", "2b"]},
    {"break out of while",
     """
     local fs, n = {}, 0
     while true do
       n = n + 1
       local a = n
       fs[n] = function() return a end
       if n == 2 then break end
     end
     #{@reuse}
     return out[1], out[2], h(), fs[1](), fs[2]()
     """, ["11/21", "12/22", "12/22", 1, 2]},
    {"break out of repeat",
     """
     local fs, n = {}, 0
     repeat
       n = n + 1
       local a = n
       fs[n] = function() return a end
       if n == 2 then break end
     until false
     #{@reuse}
     return out[1], out[2], h(), fs[1](), fs[2]()
     """, ["11/21", "12/22", "12/22", 1, 2]},
    {"break from do and if blocks that hold captured locals",
     """
     local f, g
     while true do
       do
         local a = 1
         if a == 1 then
           local b = 2
           f = function() return a end
           g = function() return b end
           break
         end
       end
     end
     #{@reuse}
     return out[1], out[2], h(), f(), g()
     """, ["11/21", "12/22", "12/22", 1, 2]},
    {"break out of an inner loop keeps the outer loop's cells",
     """
     local fs, seen = {}, {}
     for i = 1, 2 do
       local a = i * 10
       local bump = function() a = a + 1 end
       for j = 1, 3 do
         fs[#fs + 1] = function() return i * 100 + j end
         if j == 2 then break end
       end
       local z = 7
       bump()
       local g = function() return z end
       seen[i] = a .. ":" .. g()
     end
     #{@reuse}
     return out[1], out[2], h(), seen[1], seen[2], fs[1](), fs[2](), fs[3](), fs[4]()
     """, ["11/21", "12/22", "12/22", "11:7", "21:7", 101, 102, 201, 202]},
    {"nested loops that end normally",
     """
     local fs, seen = {}, {}
     for i = 1, 2 do
       for j = 1, 2 do fs[#fs + 1] = function() return i * 10 + j end end
       local z = i
       local g = function() return z end
       z = z + 5
       seen[i] = g()
     end
     #{@reuse}
     return out[1], out[2], h(), seen[1], seen[2], fs[1](), fs[2](), fs[3](), fs[4]()
     """, ["11/21", "12/22", "12/22", 6, 7, 11, 12, 21, 22]},
    {"goto out of a loop",
     """
     local f
     do
       for i = 1, 3 do
         local a = i
         f = function() return i + a end
         if i == 2 then goto done end
       end
       ::done::
     end
     #{@reuse}
     return out[1], out[2], h(), f()
     """, ["11/21", "12/22", "12/22", 4]},
    {"goto out of nested do blocks",
     """
     local f
     do
       do local a = 5; f = function() return a end; goto done end
       ::done::
     end
     #{@reuse}
     return out[1], out[2], h(), f()
     """, ["11/21", "12/22", "12/22", 5]},
    {"goto continue",
     """
     local fs = {}
     for i = 1, 3 do
       do
         local a = i
         fs[i] = function() return a end
         if i < 3 then goto continue end
       end
       ::continue::
     end
     #{@reuse}
     return out[1], out[2], h(), fs[1](), fs[2](), fs[3]()
     """, ["11/21", "12/22", "12/22", 1, 2, 3]},
    {"goto backwards past a captured local",
     """
     local fs, n = {}, 0
     do
       ::top::
       n = n + 1
       local a = n
       fs[n] = function() a = a + 10; return a end
       if n < 3 then goto top end
     end
     #{@reuse}
     return out[1], out[2], h(), fs[1](), fs[1](), fs[2](), fs[3]()
     """, ["11/21", "12/22", "12/22", 11, 21, 12, 13]},
    {"return from inside a loop",
     """
     local function find(t)
       for i, v in ipairs(t) do
         local a = v
         if i == 2 then return function() return i .. a end end
       end
     end
     local f = find({"a", "b"})
     #{@reuse}
     return out[1], out[2], h(), f(), find({"c", "d"})(), f()
     """, ["11/21", "12/22", "12/22", "2b", "2d", "2b"]},
    {"do block",
     """
     local f
     do local a, b = 1, 2; f = function() return a + b end end
     #{@reuse}
     return out[1], out[2], h(), f()
     """, ["11/21", "12/22", "12/22", 3]},
    {"if, elseif and else blocks",
     """
     local fs = {}
     local function pick(n)
       if n == 1 then local a = 1; fs[n] = function() return a end
       elseif n == 2 then local a = 2; fs[n] = function() return a end
       else local a = 3; fs[n] = function() return a end end
       #{@reuse}
       return out[1] .. " " .. out[2] .. " " .. h()
     end
     return pick(1), pick(2), pick(3), fs[1](), fs[2](), fs[3]()
     """, ["11/21 12/22 12/22", "11/21 12/22 12/22", "11/21 12/22 12/22", 1, 2, 3]},

    # A loop's exit leaves captured locals declared before it attached. `s` must
    # be the last local before the loop, so it sits right below the registers
    # the loop frees.
    {"numeric for keeps a captured local declared just before it",
     """
     local get, inc
     local s = 0
     get = function() return s end
     inc = function() s = s + 1 end
     for i = 1, 3 do s = s + 10; inc(); if i == 2 then break end end
     s = s + 1000
     inc()
     return s, get()
     """, [1023, 1023]},
    {"generic for keeps a captured local declared just before it",
     """
     local get, inc
     local s = 0
     get = function() return s end
     inc = function() s = s + 1 end
     for i in ipairs({1, 2, 3}) do s = s + 10; inc(); if i == 2 then break end end
     s = s + 1000
     inc()
     return s, get()
     """, [1023, 1023]},
    {"while keeps a captured local declared just before it",
     """
     local get, inc
     local s = 0
     get = function() return s end
     inc = function() s = s + 1 end
     while true do local a = s + 10; s = a; inc(); if s == 22 then break end end
     s = s + 1000
     inc()
     return s, get()
     """, [1023, 1023]},
    {"repeat keeps a captured local declared just before it",
     """
     local get, inc
     local s = 0
     get = function() return s end
     inc = function() s = s + 1 end
     repeat local a = s + 10; s = a; inc(); if s == 22 then break end until false
     s = s + 1000
     inc()
     return s, get()
     """, [1023, 1023]},

    # Each iteration owns its loop variable (§3.3.5).
    {"closures of one iteration share its variable and no other's",
     """
     local get, set = {}, {}
     for i = 1, 3 do
       get[i] = function() return i end
       set[i] = function(v) i = v end
     end
     local x = 50
     set[1](7)
     set[3](9)
     local g = function() return x end
     return get[1](), get[2](), get[3](), x, g()
     """, [7, 2, 9, 50, 50]},
    {"an earlier iteration's closure keeps its value during later ones",
     """
     local first, seen = nil, {}
     for k, v in ipairs({"a", "b", "c"}) do
       if not first then first = function() return v end end
       seen[k] = first()
     end
     local x = "z"
     local g = function() return x end
     return seen[1], seen[2], seen[3], first(), g()
     """, ["a", "a", "a", "a", "z"]}
  ]

  for {name, code, expected} <- @cases, engine <- [:dispatcher, :interpreter] do
    test "#{name} (#{engine})" do
      assert run(unquote(code), unquote(engine)) == unquote(expected)
    end
  end

  defp run(code, engine) do
    {:ok, ast} = Lua.Parser.parse(code)
    {:ok, proto} = Lua.Compiler.compile(ast, source: "scope_exit.lua")
    {:ok, results, _state} = Lua.VM.execute(for_engine(proto, engine), Lua.new().state)
    results
  end

  defp for_engine(proto, :dispatcher) do
    assert proto.bytecode
    proto
  end

  # A prototype without bytecode runs on the interpreter.
  defp for_engine(%Prototype{} = proto, :interpreter) do
    %{proto | bytecode: nil, prototypes: Enum.map(proto.prototypes, &for_engine(&1, :interpreter))}
  end
end
