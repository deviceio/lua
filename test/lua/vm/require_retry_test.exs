defmodule Lua.VM.RequireRetryTest do
  use ExUnit.Case, async: true

  setup do
    tmp_dir =
      Path.join(System.tmp_dir!(), "lua_require_retry_test_#{System.pid()}_#{System.unique_integer([:positive])}")

    File.mkdir_p!(tmp_dir)
    on_exit(fn -> File.rm_rf!(tmp_dir) end)

    lua = [exclude: [[:package], [:require]]] |> Lua.new() |> Lua.set_lua_paths([Path.join(tmp_dir, "?.lua")])
    %{tmp_dir: tmp_dir, lua: lua}
  end

  # Loads `m` twice, and returns whether each attempt succeeded, the second
  # value and how many times the module body ran.
  @require_twice """
  runs = 0
  local first = pcall(require, "m")
  local second, value = pcall(require, "m")
  return first, second, value, runs, package.loaded.m
  """

  for {name, failure} <- [
        {"an error", "error('boom')"},
        {"a runtime fault", "local x = nil; x()"},
        {"a failure in a nested require", "require('missing')"}
      ] do
    test "a module file that failed with #{name} is loaded again", %{tmp_dir: tmp_dir, lua: lua} do
      File.write!(Path.join(tmp_dir, "m.lua"), """
      runs = runs + 1
      if runs == 1 then #{unquote(failure)} end
      return "ok"
      """)

      assert {[false, true, "ok", 2, "ok"], _} = Lua.eval!(lua, @require_twice)
    end
  end

  test "a preload loader that failed is called again", %{lua: lua} do
    script = """
    package.preload.m = function()
      runs = runs + 1
      if runs == 1 then error("boom") end
      return "ok"
    end
    """

    assert {[false, true, "ok", 2, "ok"], _} = Lua.eval!(lua, script <> @require_twice)
  end

  test "a host function that raises inside a module leaves nothing loaded", %{lua: lua} do
    lua = Lua.set!(lua, [:explode], fn _args -> raise ArgumentError, "host" end)
    script = "package.preload.m = function() runs = runs + 1; if runs == 1 then explode() end return 'ok' end\n"

    assert {[false, true, "ok", 2, "ok"], _} = Lua.eval!(lua, script <> @require_twice)
  end

  test "a module file with a syntax error is read again", %{tmp_dir: tmp_dir, lua: lua} do
    path = Path.join(tmp_dir, "m.lua")
    File.write!(path, "return (")

    assert {[false, nil], lua} = Lua.eval!(lua, "return (pcall(require, 'm')), package.loaded.m")

    File.write!(path, "return 'fixed'")
    assert {["fixed"], _} = Lua.eval!(lua, "return require('m')")
  end

  test "a failed load is forgotten across a host call", %{lua: lua} do
    {_, lua} = Lua.eval!(lua, "package.preload.m = function() error('boom') end function load_m() require('m') end")

    assert {:error, _, lua} = Lua.call_function(lua, [:load_m], [])
    assert {[nil], _} = Lua.eval!(lua, "return package.loaded.m")
  end

  test "a true the module stored for itself before failing stays", %{lua: lua} do
    script = """
    package.preload.m = function() runs = (runs or 0) + 1; package.loaded.m = true; error("boom") end
    pcall(require, "m")
    pcall(require, "m")
    return package.loaded.m, runs
    """

    assert {[true, 1], _} = Lua.eval!(lua, script)
  end

  test "a module that requires itself gets true instead of running again", %{lua: lua} do
    script = """
    runs = 0
    package.preload.m = function()
      runs = runs + 1
      local again = require("m")
      return {again = again, loaded = package.loaded.m}
    end
    local m = require("m")
    return m.again, m.loaded, runs
    """

    assert {[true, nil, 1], _} = Lua.eval!(lua, script)
  end

  test "a module that traps a failed require inside it can try that one again", %{lua: lua} do
    script = """
    runs = 0
    package.preload.inner = function() runs = runs + 1; if runs == 1 then error("boom") end return "ok" end
    package.preload.outer = function() pcall(require, "inner"); return require("inner") end
    return require("outer"), runs
    """

    assert {["ok", 2], _} = Lua.eval!(lua, script)
  end

  test "a value the module stored for itself before failing stays", %{lua: lua} do
    script = """
    package.preload.m = function() package.loaded.m = "partial"; error("boom") end
    pcall(require, "m")
    return package.loaded.m
    """

    assert {["partial"], _} = Lua.eval!(lua, script)
  end
end
