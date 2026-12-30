defmodule Lua.VM.AdversarialChargesTest do
  # Calls which make a library function work in proportion to the size of an
  # input or the depth of the call stack. Each must count at least as much as
  # that work, also when it ends in an error, and must finish in good time.
  use ExUnit.Case, async: true

  @limit 1_000_000_000
  @long 500_000
  @deep 2_000

  # Runs `call` `times` times at a call depth of `depth`, each under pcall, and
  # returns the instructions counted beyond the same loop with an empty call.
  defp cost(setup, call, depth, times) do
    run = fn body ->
      lua = Lua.new(sandboxed: [], max_instructions: @limit)

      code = """
      #{setup}
      local function at(n)
        if n == 0 then
          for _ = 1, #{times} do pcall(function() #{body} end) end
        else
          at(n - 1)
        end
      end
      at(#{depth})
      """

      {microseconds, {_, lua}} = :timer.tc(fn -> Lua.eval!(lua, code) end)
      {lua.state.instruction_count, microseconds}
    end

    {counted, microseconds} = run.(call)
    {base, _} = run.("")
    {counted - base, microseconds}
  end

  # {name, setup, call, depth, times, units of work in one call}. A unit is a
  # byte read or written, or a stack frame passed over.
  @calls [
    {"os.date refusing a conversion after a long format", "local f = string.rep('x', #{@long}) .. '%Q'", "os.date(f, 0)",
     0, 3, @long},
    {"os.date refusing a conversion after a long expansion", "local f = string.rep('%c', 20000) .. '%Q'", "os.date(f, 0)",
     0, 3, 20_000 * 24},
    {"os.date given no time after a long format", "local f = string.rep('x', #{@long})", "os.date(f, {})", 0, 3, @long},
    {"os.date refusing a long format", "local f = string.rep('%', #{@long}) .. 'Q'", "os.date(f, 0)", 0, 3, @long},
    {"os.time reading a long numeric string", "local s = string.rep(' ', #{@long}) .. '1'",
     "os.time({year = s, month = 1, day = 1})", 0, 3, @long},
    {"os.setlocale refusing a long category", "local c = string.rep('x', #{@long})", "os.setlocale(nil, c)", 0, 3, @long},
    {"debug.traceback skipping a deep stack", "", "debug.traceback('m', 1000000)", @deep, 100, @deep},
    {"debug.traceback writing a deep stack", "", "debug.traceback('m', 2)", @deep, 20, 16 * @deep},
    {"debug.getinfo reaching past a deep stack", "", "debug.getinfo(1000000)", @deep, 100, @deep},
    {"debug.getinfo reaching a deep frame", "", "debug.getinfo(#{@deep})", @deep, 100, @deep},
    {"string.format refusing a conversion after a long string", "local s = string.rep('x', #{@long})",
     "string.format('%s%y', s, 1)", 0, 3, @long},
    {"string.format refusing an argument after a __tostring result",
     """
     local s = string.rep('x', #{@long})
     local t = setmetatable({}, {__tostring = function() return s end})
     """, "string.format('%s%d', t, 'no')", 0, 3, @long}
  ]

  for {name, setup, call, depth, times, work} <- @calls do
    test name do
      {counted, microseconds} =
        cost(unquote(setup), unquote(call), unquote(depth), unquote(times))

      # An instruction stands for up to 16 units of work, and the remainder of
      # each charge is free.
      assert counted >= unquote(times) * (div(unquote(work), 16) - 1)
      assert microseconds < 5_000_000
    end
  end

  test "a traceback past the string ceiling is paid for" do
    lua = Lua.new(max_string_bytes: 1_000, max_instructions: @limit)

    code = """
    local messages = {}
    local function at(n)
      if n == 0 then
        for i = 1, 10 do messages[i] = select(2, pcall(debug.traceback, 'm', 2)) end
      else
        at(n - 1)
      end
    end
    at(150)
    return messages[1]
    """

    {[message], lua} = Lua.eval!(lua, code)

    assert message =~ "resulting string too large"
    assert lua.state.instruction_count >= 10 * div(1_000, 16)
  end
end
