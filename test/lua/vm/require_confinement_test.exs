defmodule Lua.VM.RequireConfinementTest do
  @moduledoc """
  `require` reads module files only from the paths the host configured, and no
  other function a script can call reads or writes the host filesystem.
  """

  use ExUnit.Case, async: true

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp_dir} do
    modules = Path.join(tmp_dir, "modules")
    outside = Path.join(tmp_dir, "outside")
    File.mkdir_p!(Path.join(modules, "sub"))
    File.mkdir_p!(outside)

    File.write!(Path.join(modules, "greet.lua"), ~s|return "hello"|)
    File.write!(Path.join(modules, "sub/inner.lua"), ~s|return "inner"|)
    File.write!(Path.join(outside, "code.lua"), ~s|return "outside code"|)
    File.write!(Path.join(outside, "config"), "password = hunter2 hunter2\n")

    pattern = Path.join(modules, "?.lua")
    lua = [exclude: [[:package], [:require]]] |> Lua.new() |> Lua.set_lua_paths(pattern)

    %{lua: lua, modules: modules, outside: outside, pattern: pattern}
  end

  defp require_error(lua, name, setup \\ "") do
    {[false, message], _lua} = Lua.eval!(lua, bind("#{setup}\nreturn pcall(require, ...)", name))
    message
  end

  # Puts the module name into the chunk as a Lua string of byte escapes.
  defp bind(code, name) do
    escaped = for <<byte <- name>>, into: "", do: "\\" <> String.pad_leading(Integer.to_string(byte), 3, "0")
    String.replace(code, "...", "\"#{escaped}\"")
  end

  describe "a script assigning package.path or package.cpath" do
    test "cannot run a Lua file outside the host's paths", %{lua: lua, outside: outside} do
      message = require_error(lua, "code", "package.path = [[#{outside}/?.lua]]")

      assert message =~ "module 'code' not found"
    end

    test "cannot read a file that is not Lua", %{lua: lua, outside: outside} do
      message = require_error(lua, "config", "package.path = [[#{outside}/?]]")

      assert message =~ "module 'config' not found"
      refute message =~ "hunter2"
    end

    test "cannot widen the search through package.cpath", %{lua: lua, outside: outside} do
      message = require_error(lua, "code", "package.cpath = [[#{outside}/?.lua]]")

      assert message =~ "module 'code' not found"
    end

    test "cannot widen the search by replacing the package table", %{lua: lua, outside: outside} do
      setup = "package = {loaded = {}, preload = {}, path = [[#{outside}/?.lua]], searchers = package.searchers}"

      assert require_error(lua, "code", setup) =~ "module 'code' not found"
    end

    test "is accepted and does not stop the host's modules loading", %{lua: lua} do
      code = """
      package.path = package.path .. ";./?.lua"
      return require("greet"), package.path
      """

      assert {["hello", path], _lua} = Lua.eval!(lua, code)
      assert String.ends_with?(path, ";./?.lua")
    end
  end

  describe "without paths set by the host" do
    test "the file search finds nothing" do
      lua = Lua.new(exclude: [[:package], [:require]])

      assert require_error(lua, "test.fixtures.test_require") =~ "not found"
      assert {[""], _lua} = Lua.eval!(lua, "return package.path")
    end

    test "package.preload still works" do
      lua = Lua.new(exclude: [[:package], [:require]])

      code = """
      package.preload["virtual/mod"] = function() return "preloaded" end
      return require("virtual/mod")
      """

      assert {["preloaded"], _lua} = Lua.eval!(lua, code)
    end

    test "the sandbox-free state finds nothing either", %{outside: outside} do
      lua = Lua.new(sandboxed: [])

      assert require_error(lua, "code", "package.path = [[#{outside}/?.lua]]") =~ "not found"
    end
  end

  describe "the host's paths" do
    test "are shown to scripts in package.path", %{lua: lua, pattern: pattern} do
      assert {[^pattern], _lua} = Lua.eval!(lua, "return package.path")
    end

    test "still apply after a protected call fails", %{lua: lua} do
      code = """
      pcall(error, "x")
      pcall(require, "missing")
      return require("greet")
      """

      assert {["hello"], _lua} = Lua.eval!(lua, code)
    end

    test "are replaced by a later set_lua_paths/2", %{lua: lua, outside: outside} do
      lua = Lua.set_lua_paths(lua, [Path.join(outside, "?.lua")])

      assert {["outside code"], _lua} = Lua.eval!(lua, ~S[return require("code")])
      assert require_error(lua, "greet") =~ "not found"
    end

    test "survive garbage collection", %{lua: lua} do
      lua = Lua.gc(lua)

      assert {["hello"], _lua} = Lua.eval!(lua, ~S[return require("greet")])
    end

    test "resolve dotted names below their directory", %{lua: lua} do
      assert {["inner"], _lua} = Lua.eval!(lua, ~S[return require("sub.inner")])
    end

    test "follow symlinks the host put there", %{lua: lua, modules: modules, outside: outside} do
      File.ln_s!(Path.join(outside, "code.lua"), Path.join(modules, "linked.lua"))

      assert {["outside code"], _lua} = Lua.eval!(lua, ~S[return require("linked")])
    end
  end

  describe "module names" do
    test "with a path separator are not looked up", %{lua: lua} do
      for name <- ["sub/inner", "sub\\inner", "/greet", "../outside/code"] do
        assert require_error(lua, name) =~ "not found", inspect(name)
      end
    end

    test "with an empty part between dots are not looked up", %{lua: lua} do
      for name <- [".greet", "sub..inner", ".sub.inner", "..", ".", ""] do
        assert require_error(lua, name) =~ "not found", inspect(name)
      end
    end

    test "with a NUL byte are not looked up", %{lua: lua} do
      assert require_error(lua, "greet\0") =~ "not found"
    end

    test "cannot be absolute under a pattern that starts with the name", %{lua: lua} do
      lua = Lua.set_lua_paths(lua, "?")

      for name <- ["/etc/hosts", ".etc.hosts"] do
        message = require_error(lua, name)

        assert message =~ "not found", inspect(name)
        refute message =~ "localhost"
      end
    end
  end

  describe "other routes to the filesystem" do
    setup do
      %{open: Lua.new(sandboxed: [])}
    end

    test "there is no package.searchpath, loaders, loadlib or cpath", %{open: open} do
      code = "return package.searchpath, package.loaders, package.loadlib, package.cpath"

      assert {[nil, nil, nil, nil], _lua} = Lua.eval!(open, code)
    end

    test "the file searcher does not search by package.path", %{lua: lua, outside: outside} do
      code = """
      package.path = [[#{outside}/?.lua]]
      return package.searchers[2]("code")
      """

      assert {[reason], _lua} = Lua.eval!(lua, code)
      assert reason =~ "no file"
      refute reason =~ outside
    end

    test "the file searcher does not take a path for a module name", %{lua: lua} do
      for name <- ["../outside/code", "/etc/hosts", "..", ""] do
        {[found], _lua} = Lua.eval!(lua, bind("return type(package.searchers[2](...))", name))

        assert found == "string", inspect(name)
      end
    end

    test "there is no loadfile, io, os.remove or os.rename even unsandboxed", %{open: open} do
      assert {[nil, nil, nil, nil], _lua} = Lua.eval!(open, "return loadfile, io, os.remove, os.rename")
    end

    test "dofile reads nothing even unsandboxed", %{open: open, outside: outside} do
      assert {[false, message], _lua} = Lua.eval!(open, "return pcall(dofile, [[#{outside}/code.lua]])")
      assert message =~ "not supported"
    end

    test "os.tmpname returns a name and creates no file", %{open: open} do
      assert {[name], _lua} = Lua.eval!(open, "return os.tmpname()")
      refute File.exists?(name)
    end

    test "allowing require does not allow the others", %{lua: lua, outside: outside} do
      for call <- [
            "loadfile([[#{outside}/code.lua]])",
            "dofile([[#{outside}/code.lua]])",
            "io.open([[#{outside}/config]])",
            "io.lines([[#{outside}/config]])",
            "os.remove([[#{outside}/config]])",
            "os.rename([[#{outside}/config]], [[#{outside}/moved]])",
            "os.tmpname()",
            "os.getenv('HOME')"
          ] do
        assert {[false, message], _lua} = Lua.eval!(lua, "return pcall(function() return #{call} end)")
        assert message =~ "is sandboxed", call
      end
    end
  end
end
