defmodule RequireGuideTest do
  use ExUnit.Case, async: true

  @moduletag :tmp_dir

  @guide Path.expand("../guides/require-and-libraries.md", __DIR__)
  @external_resource @guide
  @blocks ~r/```elixir\n(.*?)\n```/s
          |> Regex.scan(File.read!(@guide), capture: :all_but_first)
          |> Enum.map(&hd/1)

  # The loader is a module, so it is defined once for the whole file.
  @blocks
  |> Enum.find(&String.starts_with?(&1, "# loader\n"))
  |> Code.eval_string()

  defp run(name, binding \\ []) do
    code = Enum.find(@blocks, &String.starts_with?(&1, "# #{name}\n"))
    {_, binding} = Code.eval_string(code, binding)
    Map.new(binding)
  end

  defp write!(dir, path, source) do
    path = Path.join(dir, path)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, source)
  end

  test "every block in the guide has a test here" do
    names = Enum.map(@blocks, &hd(String.split(&1, "\n")))

    assert names == [
             "# from a directory",
             "# preload",
             "# loaded",
             "# searcher",
             "# loader",
             "# use the loader",
             "# vendored",
             "# shims",
             "# loadstring",
             "# penlight"
           ]
  end

  test "loads a module from a directory", %{tmp_dir: dir} do
    write!(dir, "greeting.lua", "return { hello = function(n) return 'hello ' .. n end }")

    assert run("from a directory", lua_dir: dir).message == "hello Ada"
  end

  test "preloads modules from memory" do
    assert run("preload").message == "hello Ada"
  end

  test "puts an Elixir library in package.loaded" do
    assert run("loaded").shouted == "HI"
  end

  test "looks modules up with a searcher" do
    binding = run("searcher")
    assert binding.message == "hello Ada"

    lua = Lua.new(sandbox: Lua.Sandbox.allow("require"))
    lua = Lua.set!(lua, ["find_module"], binding.find_module)
    code = "table.insert(package.searchers, find_module) return pcall(require, 'nope')"

    assert {[false, message], _} = Lua.eval!(lua, code)
    assert message =~ "no module 'nope' in the store"
  end

  test "uses the loader" do
    assert run("use the loader").doubled == 42
  end

  describe "the loader" do
    defp new(modules, lua \\ Lua.new()), do: apply(ModuleLoader, :new, [modules, lua])

    defp eval(lua, code), do: elem(Lua.eval!(lua, code), 0)

    test "runs a module once and passes it its name" do
      lua = new(%{"a.b" => "runs = (runs or 0) + 1 return { name = ... }"})

      assert eval(lua, "return require('a.b') == require('a.b'), require('a.b').name, runs") ==
               [true, "a.b", 1]
    end

    test "reports a missing module, a cycle and a syntax error to pcall" do
      lua =
        new(%{
          "a" => "return require('b')",
          "b" => "return require('a')",
          "bad" => "x = = 1"
        })

      for {name, message} <- [
            {"nope", "module 'nope' not found"},
            {"a", "circular require of 'a'"},
            {"bad", "error loading module 'bad'"}
          ] do
        assert [false, error] = eval(lua, "return pcall(require, '#{name}')")
        assert error =~ message
      end

      # A failed load leaves nothing behind, so a retry fails the same way.
      assert [false, error] = eval(lua, "return pcall(require, 'a')")
      assert error =~ "circular require of 'a'"
    end

    test "names the module in a runtime error" do
      lua = new(%{"boom" => "\nerror('kaboom')"})

      assert [false, error] = eval(lua, "return pcall(require, 'boom')")
      assert error =~ "boom:2: kaboom"
    end

    test "counts a module's work against :max_instructions" do
      lua = new(%{"spin" => "while true do end"}, Lua.new(max_instructions: 1_000))

      assert_raise Lua.RuntimeException, ~r/instruction budget/, fn -> eval(lua, "require('spin')") end
    end

    test "leaves load, package and load_module unavailable" do
      lua = new(%{})

      assert eval(lua, "return load_module") == [nil]
      assert_raise Lua.RuntimeException, ~r/sandboxed/, fn -> eval(lua, "load('return 1')") end
    end
  end

  describe "the hooks table" do
    setup do
      %{lua: Lua.new(sandbox: Lua.Sandbox.allow("require"))}
    end

    test "loaders, searchpath, cpath and loadlib are absent", %{lua: lua} do
      code = "return package.loaders, package.searchpath, package.cpath, package.loadlib"

      assert {[nil, nil, nil, nil], _} = Lua.eval!(lua, code)
    end

    test "searchers and config are there", %{lua: lua} do
      code = "return #package.searchers, package.config"

      assert {[2, "/\n;\n?\n!\n-\n"], _} = Lua.eval!(lua, code)
    end

    test "__index loaders are ignored", %{lua: lua} do
      for setup <- [
            "setmetatable(package.preload, { __index = function() return function() return 1 end end })",
            "setmetatable(package.loaded, { __index = function() return 1 end })"
          ] do
        assert_raise Lua.RuntimeException, ~r/not found/, fn -> Lua.eval!(lua, setup <> " require('x')") end
      end
    end

    test "a circular require returns true", %{lua: lua} do
      code = """
      package.preload.a = function() return { b = require('b') } end
      package.preload.b = function() return { a = require('a') } end
      return require('a').b.a
      """

      assert {[true], _} = Lua.eval!(lua, code)
    end

    test "preload comes before the files, which are the fallback", %{tmp_dir: dir} do
      write!(dir, "both.lua", "return 'file'")
      write!(dir, "disk.lua", "return 'disk'")
      lua = Lua.new(sandbox: Lua.Sandbox.require_from(dir))

      code = "package.preload.both = function() return 'preload' end return require('both'), require('disk')"

      assert {["preload", "disk"], _} = Lua.eval!(lua, code)
    end

    test "a module file receives its name and the file it was read from", %{tmp_dir: dir} do
      write!(dir, "args.lua", "return { select('#', ...), ... }")
      lua = Lua.new(sandbox: Lua.Sandbox.require_from(dir))
      path = Path.join(dir, "args.lua")

      assert {[2, "args", ^path], _} = Lua.eval!(lua, "local seen = require('args') return seen[1], seen[2], seen[3]")
    end
  end

  # The real libraries are not in this repository, so these stand in for them.
  test "loads a vendored library", %{tmp_dir: dir} do
    write!(dir, "json.lua", ~S|return { encode = function(t) return '{"name":"' .. t.name .. '"}' end }|)

    assert run("vendored", vendor_dir: dir).encoded == ~S|{"name":"Ada"}|
  end

  test "defines the 5.1 names" do
    assert run("shims").results == [2, 8.0, 4, 5]
  end

  test "aliases loadstring" do
    assert run("loadstring").answer == 42
  end

  test "loads Penlight without shims", %{tmp_dir: dir} do
    write!(dir, "pl/List.lua", """
    assert(not tostring(assert):match('builtin'))
    assert(package.config:sub(1, 1) == '/')

    return function(t)
      return { sorted = function() table.sort(t) return { concat = function(_, sep) return table.concat(t, sep) end } end }
    end
    """)

    assert run("penlight", penlight_dir: dir).joined == "1,2,3"
  end
end
