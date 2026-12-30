defmodule Lua.VM.LibraryMetamethodTest do
  @moduledoc """
  Which metamethods the base and table libraries consult, per Lua 5.3 §2.4,
  §6.1 and §6.6.
  """

  use ExUnit.Case, async: true

  # Every read, write and length lookup of `proxy` is recorded in `log`.
  @proxy """
  local log, store = {}, {3, 1, 2}
  local proxy = setmetatable({}, {
    __index = function(_, k) log[#log + 1] = "get " .. k; return store[k] end,
    __newindex = function(_, k, v) log[#log + 1] = "set " .. k; store[k] = v end,
    __len = function() log[#log + 1] = "len"; return #store end,
  })
  local function seen() return table.concat(log, ", ") end
  """

  # A table with a `__name`, as a host or a library names its own types.
  @thing ~S|local thing = setmetatable({}, {__name = "Thing"})|

  cases = [
    {"pairs passes the table to __pairs and walks what it returns",
     """
     local t = setmetatable({}, {__pairs = function(self)
       return function(subject, k) if not k then return 1, subject == self end end, self, nil
     end})
     local out = ""
     for k, v in pairs(t) do out = out .. k .. "=" .. tostring(v) end
     return out
     """, ["1=true"]},
    {"pairs keeps the first three results of __pairs",
     """
     local t = setmetatable({}, {__pairs = function() return next, {}, nil end})
     local a, b, c = pairs(t)
     return a == next, type(b), c
     """, [true, "table", nil]},
    {"pairs pads the results of __pairs with nil",
     """
     local t = setmetatable({}, {__pairs = function() end})
     local a, b, c = pairs(t)
     return a, b, c
     """, [nil, nil, nil]},
    {"pairs calls a __pairs that is a callable table",
     """
     local callable = setmetatable({}, {__call = function() return "called" end})
     return (pairs(setmetatable({}, {__pairs = callable})))
     """, ["called"]},
    {"next ignores __pairs",
     """
     local t = setmetatable({x = 1}, {__pairs = function() error("not called") end})
     return next(t)
     """, ["x", 1]},
    {"__ipairs is not consulted",
     """
     local t = setmetatable({10}, {__ipairs = function() error("not called") end})
     local out = 0
     for _, v in ipairs(t) do out = out + v end
     return out
     """, [10]},
    {"ipairs reads through __index",
     @proxy <>
       """
       for _ in ipairs(proxy) do end
       return seen()
       """, ["get 1, get 2, get 3, get 4"]},
    {"# calls __len", @proxy <> "local n = #proxy return n, seen()", [3, "len"]},
    {"# ignores __len on a string",
     """
     return #"abc"
     """, [3]},
    {"rawlen, rawget and rawset ignore the metamethods",
     @proxy <>
       """
       rawset(proxy, 1, "raw")
       return rawlen(proxy), rawget(proxy, 2), seen()
       """, [1, nil, ""]},
    {"table.insert at the end uses __len and __newindex", @proxy <> "table.insert(proxy, 9) return store[4], seen()",
     [9, "len, set 4"]},
    {"table.insert in the middle shifts through __index and __newindex",
     @proxy <> "table.insert(proxy, 3, 9) return seen()", ["len, get 3, set 4, set 3"]},
    {"table.remove uses all three",
     @proxy <>
       """
       local removed = table.remove(proxy, 2)
       return removed, seen()
       """, [1, "len, get 2, get 3, set 2, set 3"]},
    {"table.concat uses __len and __index",
     @proxy <>
       """
       local joined = table.concat(proxy, "+")
       return joined, seen()
       """, ["3+1+2", "len, get 1, get 2, get 3"]},
    {"table.unpack uses __len and __index",
     @proxy <>
       """
       local a, b, c = table.unpack(proxy)
       return a, b, c, seen()
       """, [3, 1, 2, "len, get 1, get 2, get 3"]},
    {"table.sort uses all three", @proxy <> "table.sort(proxy) return store[1], store[2], store[3], seen()",
     [1, 2, 3, "len, get 1, get 2, get 3, set 1, set 2, set 3"]},
    {"table.move reads through __index and writes through __newindex",
     @proxy <> "table.move(proxy, 1, 2, 2, proxy) return seen()", ["get 2, set 3, get 1, set 2"]},
    {"tostring uses __name", @thing <> ~S| return (tostring(thing):match("^Thing: ") ~= nil)|, [true]},
    {"__close does nothing",
     """
     local closed = false
     do local t = setmetatable({}, {__close = function() closed = true end}) end
     return closed
     """, [false]}
  ]

  for {name, script, expected} <- cases do
    test name do
      assert {unquote(Macro.escape(expected)), _lua} = Lua.eval!(Lua.new(), unquote(script))
    end
  end

  test "a to-be-closed variable is a syntax error, as before Lua 5.4" do
    assert_raise Lua.CompilerException, fn -> Lua.eval!(Lua.new(), "local x <close> = 1") end
  end

  test "a __pairs that never returns stops at the instruction budget" do
    lua = Lua.new(max_instructions: 10_000)

    assert_raise Lua.RuntimeException, ~r/instruction budget/, fn ->
      Lua.eval!(lua, "pairs(setmetatable({}, {__pairs = function() while true do end end}))")
    end
  end

  test "calling __pairs is charged against the instruction budget" do
    script = fn metatable ->
      "local t = setmetatable({}, #{metatable}) for _ = 1, 1000 do pairs(t) end return true"
    end

    lua = Lua.new(max_instructions: 1500)

    assert {[true], _lua} = Lua.eval!(lua, script.("{}"))

    assert_raise Lua.RuntimeException, ~r/instruction budget/, fn ->
      Lua.eval!(lua, script.("{__pairs = function() end}"))
    end
  end
end
