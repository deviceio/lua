defmodule Lua.VM.BaseLibraryChargesTest do
  # What the base library does in proportion to a string's size, to the depth of
  # the stack or to the calls of a metamethod counts against `:max_instructions`,
  # and stays counted when the call raises.
  use ExUnit.Case, async: true

  # Generous, so that a slow machine passes and a walk of the stack on every
  # call does not.
  @milliseconds 10_000

  @prelude """
  local function deep(n, f)
    if n == 0 then return f() end
    return (deep(n - 1, f))
  end
  """

  # {what, the script, the least it may count}. A unit of work is one byte or
  # one element, and 16 units are one instruction.
  @cases [
    {"error at level 2 deep in the stack",
     "deep(50000, function() for _ = 1, 100 do pcall(function() error('x', 2) end) end end)", div(100 * 50_000, 16)},
    {"error called by pcall at a level far down the stack",
     "deep(50000, function() for _ = 1, 200 do pcall(error, 'x', 40000) end end)", 200},
    {"error at a level far down the frames it may count",
     "deep(50000, function() for _ = 1, 20 do pcall(deep, 30000, function() error('x', 25000) end) end end)",
     div(20 * 80_000, 16)},
    {"error at a level past the stack",
     "deep(50000, function() for _ = 1, 100 do pcall(function() error('x', 1000000000) end) end end)",
     div(100 * 50_000, 16)},
    {"a long message which gains a position",
     "local s = string.rep('x', 100000) for _ = 1, 20 do pcall(function() error(s) end) end", div(20 * 100_000, 16)},
    {"a long load mode", "local m = string.rep('t', 100000) for _ = 1, 20 do load('', 'c', m) end",
     div(20 * 100_000, 16)},
    {"a long load mode which refuses", "local m = string.rep('b', 100000) for _ = 1, 20 do load('', 'c', m) end",
     div(20 * 2 * 100_000, 16)},
    {"a long __name", "local t = setmetatable({}, {__name = string.rep('n', 100000)}) for _ = 1, 20 do tostring(t) end",
     div(20 * 100_000, 16)},
    {"a long message a load reader raises",
     "local name = string.rep('f', 100000) local reader = load('local t = {} return function() t.' .. name .. '() end')() " <>
       "for _ = 1, 20 do load(reader) end", 4 * div(20 * 100_000, 16)},
    {"__pairs called many times",
     "local t = setmetatable({}, {__pairs = function() return next, {} end}) for _ = 1, 1000 do pairs(t) end", 1_000}
  ]

  for {what, script, floor} <- @cases do
    test "#{what} is counted" do
      {microseconds, {_, lua}} =
        :timer.tc(fn ->
          Lua.eval!(Lua.new(sandboxed: [], max_instructions: 1_000_000_000), @prelude <> unquote(script))
        end)

      assert lua.state.instruction_count >= unquote(floor)
      assert microseconds < @milliseconds * 1_000
    end
  end

  # {what, the options, a script which leaves the library's error in pcall, the
  # least it may count}
  @raising [
    {"a __name too long to write after a __tostring which worked",
     """
     local a = setmetatable({}, {__tostring = function() for _ = 1, 10000 do end return 'a' end})
     local b = setmetatable({}, {__name = string.rep('n', 2000)})
     pcall(print, a, b)
     """, 10_000},
    {"a load reader which passes the string limit after working",
     """
     local piece = string.rep('x', 600)
     pcall(load, function() for _ = 1, 10000 do end return piece end)
     """, 10_000}
  ]

  for {what, script, floor} <- @raising do
    test "#{what} stays counted" do
      lua = Lua.new(sandboxed: [], max_instructions: 1_000_000_000, max_string_bytes: 2_000)
      {_, lua} = Lua.eval!(lua, unquote(script))

      assert lua.state.instruction_count >= unquote(floor)
    end
  end

  test "a budget spent adding a position is returned to a host callback" do
    test = self()

    lua =
      [sandboxed: [], max_instructions: 100]
      |> Lua.new()
      |> Lua.set!(["run"], fn [function, message], lua ->
        send(test, Lua.call_function(lua, function, [message]))
        []
      end)

    script = "return function(message) run(function(m) error(m, 3) end, message) end"
    {[outer], lua} = Lua.eval!(lua, script, decode: false)
    Lua.call_function(lua, outer, [String.duplicate("x", 2_000)])

    assert_received {:error, %Lua.RuntimeException{value: "instruction budget exceeded"}, _}
  end

  test "load refuses a chunk before it looks at the mode" do
    script = "local m = string.rep('b', 100000) return pcall(load, {}, nil, m)"
    lua = Lua.new(sandboxed: [], max_instructions: 8_000)

    assert {[false, "bad argument #1 to 'load'" <> _], _} = Lua.eval!(lua, script)
  end

  test "a level of error finds the same frame whatever the limits are" do
    script = """
    local out = {}
    local function at(level)
      local function raise() error('x', level) end
      local _, message = pcall(function() raise() end)
      out[#out + 1] = message
    end
    for level = 1, 5 do
      at(level)
      table.sort({2, 1}, function(a, b) at(level) return a < b end)
      string.gsub('a', 'a', function() at(level) end)
      local object = setmetatable({}, {__call = function() at(level) end, __index = function() at(level) end})
      object()
      local _ = object.field
      pcall(pcall, object)
      for _ in function() at(level) end do end
    end
    return table.concat(out, '\\n')
    """

    [unlimited, limited] =
      for options <- [[], [max_instructions: 1_000_000, max_call_depth: 100]] do
        {[result], _} = Lua.eval!(Lua.new(options), script)
        result
      end

    assert unlimited == limited
  end
end
