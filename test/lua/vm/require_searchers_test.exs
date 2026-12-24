defmodule Lua.VM.RequireSearchersTest do
  @moduledoc """
  `require` as the Lua 5.3 manual §6.3 describes it: it asks each of
  `package.searchers` for a loader, and returns what ends up in
  `package.loaded`.
  """

  use ExUnit.Case, async: true

  setup do
    %{lua: Lua.new(sandbox: Lua.Sandbox.allow("require"))}
  end

  defp run(lua, code) do
    {results, _lua} = Lua.eval!(lua, code)
    results
  end

  describe "package.searchers" do
    test "holds the preload and the file searcher", %{lua: lua} do
      assert run(lua, "return #package.searchers, type(package.searchers[1]), type(package.searchers[2])") ==
               [2, "function", "function"]
    end

    test "a searcher a script appends supplies a loader and its second argument", %{lua: lua} do
      code = """
      local seen
      table.insert(package.searchers, function(name)
        return function(...) seen = {...} return "loaded " .. name end, "extra"
      end)
      local value = require("virtual")
      return value, seen[1], seen[2], package.loaded.virtual
      """

      assert run(lua, code) == ["loaded virtual", "virtual", "extra", "loaded virtual"]
    end

    test "the strings searchers return make up the message, in order", %{lua: lua} do
      code = """
      table.insert(package.searchers, function(name) return "\\n\\tnot in the database: " .. name end)
      table.insert(package.searchers, function() return 7 end)
      table.insert(package.searchers, function() return {} end)
      table.insert(package.searchers, function() end)
      return pcall(require, "gone")
      """

      assert run(lua, code) == [
               false,
               "module 'gone' not found:\n\tno field package.preload['gone']\n\tnot in the database: gone7"
             ]
    end

    test "the message is held to the string limit", %{lua: _lua} do
      lua = Lua.new(sandbox: Lua.Sandbox.allow("require"), max_string_bytes: 1_000)

      code = """
      for _ = 1, 3 do table.insert(package.searchers, function() return ("x"):rep(400) end) end
      return pcall(require, "gone")
      """

      assert [false, message] = run(lua, code)
      assert message =~ "resulting string too large"
    end

    test "a standard searcher called directly holds its string to the limit" do
      lua = Lua.new(sandbox: Lua.Sandbox.allow("require"), max_string_bytes: 100)
      lua = Lua.set_lua_paths(lua, ["nowhere/a/?.lua", "nowhere/b/?.lua"])

      for index <- [1, 2] do
        assert [false, message] = run(lua, "return pcall(package.searchers[#{index}], ('x'):rep(90))")
        assert message =~ "resulting string too large"
      end
    end

    test "are asked in the order the table has them", %{lua: lua} do
      code = """
      package.preload.m = function() return "preload" end
      table.insert(package.searchers, 1, function() return function() return "first" end end)
      return require("m")
      """

      assert run(lua, code) == ["first"]
    end

    test "with none left, nothing is found", %{lua: lua} do
      code = "package.preload.m = function() end package.searchers = {} return pcall(require, 'm')"

      assert run(lua, code) == [false, "module 'm' not found:"]
    end

    test "must be a table", %{lua: lua} do
      for value <- ["nil", "1", "print"] do
        assert [false, message] = run(lua, "package.searchers = #{value} return pcall(require, 'm')")
        assert message =~ "'package.searchers' must be a table"
      end
    end

    test "an error from a searcher reaches the caller, with what it had changed", %{lua: lua} do
      code = """
      local asked = {}
      package.searchers = {function(name) asked[#asked + 1] = name error({code = 1}) end}
      local ok, err = pcall(require, "m")
      return ok, err.code, asked[1]
      """

      assert run(lua, code) == [false, 1, "m"]
    end

    test "what searchers changed stays after nothing is found", %{lua: lua} do
      code = """
      local asked = 0
      table.insert(package.searchers, function() asked = asked + 1 end)
      pcall(require, "m")
      return asked
      """

      assert run(lua, code) == [1]
    end

    test "a preload entry that is not a function is not a loader", %{lua: lua} do
      assert [false, message] = run(lua, "package.preload.m = 5 return pcall(require, 'm')")
      assert message == "module 'm' not found:5"
    end

    @tag :tmp_dir
    test "the file searcher returns a loader and the file's path", %{tmp_dir: dir} do
      File.write!(Path.join(dir, "args.lua"), "return { ... }")
      lua = Lua.new(sandbox: Lua.Sandbox.require_from(dir))
      path = Path.join(dir, "args.lua")

      code = """
      local loader, extra = package.searchers[2]("args")
      local seen = loader("one", "two")
      return extra, seen[1], seen[2], package.loaded.args
      """

      assert run(lua, code) == [path, "one", "two", nil]
    end

    @tag :tmp_dir
    test "a file that does not compile fails the search", %{tmp_dir: dir} do
      File.write!(Path.join(dir, "broken.lua"), "return (")
      lua = Lua.new(sandbox: Lua.Sandbox.require_from(dir))

      assert [false, message] = run(lua, "return pcall(require, 'broken')")
      assert message =~ "error loading module 'broken' from file '#{Path.join(dir, "broken.lua")}'"
    end
  end

  describe "what require returns" do
    test "what the loader put in package.loaded, when it returns nothing", %{lua: lua} do
      code = "package.preload.m = function() package.loaded.m = 'set' end return require('m'), package.loaded.m"

      assert run(lua, code) == ["set", "set"]
    end

    test "the loader's value over what it put in package.loaded", %{lua: lua} do
      for value <- [2, false] do
        code = "package.preload.m = function() package.loaded.m = 1 return #{value} end return require('m')"

        assert run(lua, code) == [value]
      end
    end

    test "true when there is still nothing", %{lua: lua} do
      assert run(lua, "package.preload.m = function() end return require('m'), package.loaded.m") == [true, true]
    end

    test "false from a loader, which runs again the next time", %{lua: lua} do
      code = """
      local runs = 0
      package.preload.m = function() runs = runs + 1 return false end
      local a, b = require("m"), require("m")
      return a, b, runs, package.loaded.m
      """

      assert run(lua, code) == [false, false, 2, false]
    end
  end

  test "package.config is the Lua 5.3 default", %{lua: lua} do
    assert run(lua, "return package.config") == ["/\n;\n?\n!\n-\n"]
  end

  test "tostring of a built-in function reads like any function's and tells two apart", %{lua: lua} do
    [print_one, print_two, type_one] = run(lua, "return tostring(print), tostring(print), tostring(type)")

    assert print_one =~ ~r/\Afunction: 0x[0-9A-F]+\z/
    assert print_one == print_two
    assert print_one != type_one
  end

  describe "sandboxing" do
    @tag :tmp_dir
    test "a host that blocks require but not package has closed the file searcher too", %{tmp_dir: dir} do
      File.write!(Path.join(dir, "secret.lua"), "return 'read'")

      for path <- [[:require], ["_G", "require"]] do
        lua = Lua.new(sandbox: Lua.Sandbox.require_from(dir))
        lua = Lua.sandbox(lua, path)

        assert run(lua, "return package.searchers[2]('secret')") == ["\n\trequire is sandboxed"]
      end
    end

    @tag :tmp_dir
    test "a script that wraps require still loads files", %{tmp_dir: dir} do
      File.write!(Path.join(dir, "m.lua"), "return 'read'")
      lua = Lua.new(sandbox: Lua.Sandbox.require_from(dir))

      code = """
      local original = require
      require = function(name) return original(name) end
      return require("m")
      """

      assert run(lua, code) == ["read"]
    end

    test "the default sandbox blocks require and package" do
      assert [false, message] = run(Lua.new(), "return pcall(require, 'm')")
      assert message =~ "sandboxed"
      assert [false, _] = run(Lua.new(), "return pcall(function() return package.searchers end)")
    end

    test "blocking package closes require", %{lua: lua} do
      lua = Lua.sandbox(lua, [:package])

      assert [false, message] = run(lua, "return pcall(require, 'm')")
      assert message =~ "'package' must be a table"
      refute Lua.Sandbox.allowed?(Lua.Sandbox.of(lua), "require")
    end
  end
end
