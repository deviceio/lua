defmodule Lua.DebugSandboxTest do
  @moduledoc """
  Pins what the default sandbox leaves of the `debug` library: `traceback` and
  `getinfo`, neither of which hands a script anything a function captured.
  """

  use ExUnit.Case, async: true

  @allowed ["getinfo", "traceback"]

  # A host that keeps things from the scripts it runs: a key and a permission
  # table in locals, settings behind a locked metatable, and a function with an
  # environment of its own.
  @host """
  local api_key = "EXAMPLE_KEY"
  local allowed = { read = true }

  function sign(body) return api_key .. ":" .. body end

  function run(op)
    if allowed[op] then return "ran " .. op end
    return "denied " .. op
  end

  local settings = { mode = "safe" }
  config = setmetatable({}, {
    __index = settings,
    __newindex = function() error("config is read-only") end,
    __metatable = "locked"
  })
  function mode() return config.mode end

  local host_only = { admin_token = "EXAMPLE_ADMIN", tostring = tostring }
  do
    local _ENV = host_only
    function whoami() return tostring("host") end
    host_only.export = whoami
  end
  whoami = host_only.export
  """

  defp host do
    {_, lua} = Lua.eval!(Lua.new(), @host)
    lua
  end

  defp debug_names(lua) do
    {[names], _} =
      Lua.eval!(lua, """
      local names = {}
      for name in pairs(debug) do names[#names + 1] = name end
      table.sort(names)
      return table.concat(names, " ")
      """)

    String.split(names)
  end

  defp sandboxed?(lua, name) do
    {[ok, message], _} =
      Lua.eval!(lua, "local ok, message = pcall(debug.#{name}) return ok, tostring(message)")

    not ok and message =~ "debug.#{name}() is sandboxed"
  end

  defp assert_blocked(lua, name, code) do
    assert_raise Lua.RuntimeException, ~r/debug\.#{name}\(.*\) is sandboxed/, fn ->
      Lua.eval!(lua, code)
    end
  end

  describe "the default sandbox" do
    test "closes every debug function but traceback and getinfo" do
      lua = Lua.new()
      names = debug_names(lua)

      assert @allowed -- names == []
      assert Enum.reject(names, &sandboxed?(lua, &1)) == @allowed
    end

    test "leaves traceback and getinfo callable" do
      code = "return type(debug.traceback()), debug.getinfo(print).what"

      assert {["string", "C"], _} = Lua.eval!(Lua.new(), code)
    end

    test "gives require the same closed table" do
      lua = Lua.new(exclude: [[:require], [:package]])

      assert_blocked(lua, "getupvalue", ~s|return require("debug").getupvalue(print, 1)|)
    end
  end

  describe ":exclude" do
    test "opens the functions it names and no others" do
      lua = Lua.new(exclude: [[:debug, :getupvalue]])
      names = debug_names(lua)

      assert {["x"], _} =
               Lua.eval!(lua, "local x = 1 local function f() return x end return (debug.getupvalue(f, 1))")

      assert Enum.reject(names, &sandboxed?(lua, &1)) == Enum.sort(["getupvalue" | @allowed])
    end

    test "matches paths exactly, so [:debug] opens nothing" do
      lua = Lua.new(exclude: [[:debug]])

      assert Enum.reject(debug_names(lua), &sandboxed?(lua, &1)) == @allowed
    end
  end

  describe "a host's own sandbox list" do
    test "closes only what it lists" do
      for lua <- [Lua.new(sandboxed: []), Lua.new(sandboxed: [[:os, :exit]])],
          name <- debug_names(lua) do
        refute sandboxed?(lua, name), "debug.#{name} is sandboxed"
      end
    end
  end

  describe "debug.getinfo" do
    test "never hands out the function itself" do
      code = """
      local x = 1
      local function f() return x end
      local function check(info)
        assert(info.func == nil)
        for _, value in pairs(info) do assert(type(value) ~= "function") end
      end
      for _, what in ipairs({"f", "flnStu"}) do
        check(debug.getinfo(f, what))
        check(debug.getinfo(print, what))
        check(debug.getinfo(1, what))
        check(debug.getinfo(2, what))
      end
      check(debug.getinfo())
      return true
      """

      assert {[true], _} = Lua.eval!(Lua.new(), code)
    end
  end

  describe "a script cannot get at what the host kept" do
    test "a captured local" do
      assert_blocked(host(), "getupvalue", """
      for i = 1, 20 do
        local name, value = debug.getupvalue(sign, i)
        if name == "api_key" then return value end
      end
      """)
    end

    test "a captured table, to rewrite it" do
      lua = host()

      assert_blocked(lua, "setupvalue", ~s|debug.setupvalue(run, 1, { delete = true })|)
      assert {["denied delete"], _} = Lua.eval!(lua, ~s|return run("delete")|)
    end

    test "a metatable behind __metatable" do
      lua = host()

      assert_blocked(lua, "getmetatable", ~s|debug.getmetatable(config).__index.mode = "unsafe"|)
      assert {["safe", "locked"], _} = Lua.eval!(lua, "return mode(), getmetatable(config)")
    end

    test "the __metatable lock, to remove it" do
      lua = host()

      assert_blocked(lua, "setmetatable", "debug.setmetatable(config, nil)")

      assert {[false, "locked"], _} =
               Lua.eval!(lua, "return (pcall(setmetatable, config, {})), getmetatable(config)")
    end

    test "a function's _ENV" do
      assert_blocked(host(), "getupvalue", """
      local _, env = debug.getupvalue(whoami, 1)
      return env.admin_token
      """)
    end

    test "a function's _ENV, to swap it" do
      lua = host()

      assert_blocked(lua, "setupvalue", ~s|debug.setupvalue(whoami, 1, { tostring = function() return "script" end })|)
      assert {["host"], _} = Lua.eval!(lua, "return whoami()")
    end
  end
end
