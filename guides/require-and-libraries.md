# `require` and third-party libraries

How a script gets code that is not in the script itself: files in a directory,
modules that live in a database or in memory, and libraries written by other
people.

`require` is off by default. Turn it on with
[`Lua.Sandbox`](sandboxing.md#which-files-require-can-read), or replace it with
your own, as below.

## Modules in a directory

`Lua.Sandbox.require_from/1` turns `require` on for one directory. `lua_dir` is
yours, for example `Application.app_dir(:my_app, "priv/lua")`, holding a
`greeting.lua`:

```elixir
# from a directory
lua = Lua.new(sandbox: Lua.Sandbox.require_from(lua_dir))

{[message], _lua} =
  Lua.eval!(lua, """
  local greeting = require("greeting")
  return greeting.hello("Ada")
  """)
```

`require("a.b")` reads `a/b.lua`. A plain directory means `dir/?.lua`; to also
load `dir/name/init.lua`, pass a second pattern:
`require_from([dir, Path.join(dir, "?/init.lua")])`. Each module runs once, and
later calls return the cached value. As in PUC-Lua, a module file receives two
arguments, the module's name and the path of the file it was read from, so
`local name, path = ...` at its top level reads both.

## Which standard hooks work

| Hook | Supported | Notes |
| --- | --- | --- |
| `package.loaded` | yes | `require` returns what is there. A `false` entry counts as not loaded. |
| `package.preload` | yes | Looked at first. The loader must be a function; it is called with the module name and `":preload:"`. |
| `package.searchers` | yes | Holds the preload searcher and the file searcher. `require` asks each in order, and yours too. |
| `package.path` | read-only in effect | Changing it does not change where `require` looks. |
| `package.config` | yes | The Lua 5.3 default. |
| `package.loaders`, `package.searchpath`, `package.cpath`, `package.loadlib` | no | `nil`. |

As in PUC-Lua, a searcher is called with the module name and returns a loader,
with an optional second value for it, or a string saying why it found nothing.
The strings make up the `module 'x' not found` message. A loader's return value
goes into `package.loaded`; when it returns nothing, what it stored there itself
is kept, and failing that `true`. There are no C searchers.

The file searcher reads the directories you configured, not `package.path`, so a
script that calls it, or adds a searcher of its own, reaches nothing it could
not reach already.

Metamethods on `package.loaded` and `package.preload` are ignored, so an
`__index` function cannot load modules on demand. Add a searcher for that.

With the built-in `require`, a circular `require` does not fail: the inner call
returns `true` instead of the module.

## Modules that are not on disk

### You know them all up front: `package.preload`

Compile each source into a function and put it in `package.preload`. Nothing
runs until a script asks for the module.

```elixir
# preload
sources = %{
  "greeting" => "return { hello = function(name) return 'hello ' .. name end }"
}

lua = Lua.new(sandbox: Lua.Sandbox.allow("require"))

lua =
  Enum.reduce(sources, lua, fn {name, source}, lua ->
    chunk = "return function(...) " <> source <> "\nend"
    {[loader], lua} = Lua.eval!(lua, chunk, source: name, decode: false)
    Lua.set!(lua, ["package", "preload", name], loader)
  end)

{[message], _lua} = Lua.eval!(lua, "return require('greeting').hello('Ada')")
```

`allow("require")` gives no directories, so scripts can load only what you put
there. Use `require_from(dir)` instead and `require` falls back to files for
names that are not preloaded.

A library written in Elixir can go straight into `package.loaded`:

```elixir
# loaded
lua = Lua.new(sandbox: Lua.Sandbox.allow("require"))
lua = Lua.set!(lua, ["package", "loaded", "host"], %{shout: fn [s] -> [String.upcase(s)] end})

{[shouted], _lua} = Lua.eval!(lua, "return require('host').shout('hi')")
```

### You look them up when asked: a searcher

When there are too many modules to preload, or they belong to a user you only
know at run time, append a searcher to `package.searchers`. Here the store is a
map; put your database query where `Map.fetch/2` is.

```elixir
# searcher
sources = %{"greeting" => "return { hello = function(name) return 'hello ' .. name end }"}

find_module = fn [name], lua ->
  case Map.fetch(sources, name) do
    {:ok, source} ->
      chunk = "return function(...) " <> source <> "\nend"
      {[loader], lua} = Lua.eval!(lua, chunk, source: name, decode: false)
      {loader, lua} = Lua.encode!(lua, loader)
      {[loader], lua}

    :error ->
      {["\n\tno module '#{name}' in the store"], lua}
  end
end

lua = Lua.new(sandbox: Lua.Sandbox.allow("require"))
lua = Lua.set!(lua, ["find_module"], find_module)
{_, lua} = Lua.eval!(lua, "table.insert(package.searchers, find_module) find_module = nil")

{[message], _lua} = Lua.eval!(lua, "return require('greeting').hello('Ada')")
```

A script that can use `require` can change `package.searchers` too, so do not
count on your searcher being asked, or being the only one.

### With the default sandbox: your own `require`

To leave `require` and `package` off, define `require` yourself. Elixir finds
and compiles the source; a few lines of Lua cache it and catch cycles.

```elixir
# loader
defmodule ModuleLoader do
  use Lua.API

  @require """
  local load_module, cache, loading = load_module, {}, {}
  _G.load_module = nil

  function require(name)
    if cache[name] ~= nil then return cache[name] end
    if loading[name] then error("circular require of '" .. name .. "'", 2) end

    local loader, problem = load_module(name)
    if not loader then error(problem or "module '" .. name .. "' not found", 2) end

    loading[name] = true
    local ok, result = pcall(loader, name)
    loading[name] = nil
    if not ok then error(result, 0) end

    if result == nil then result = true end
    cache[name] = result
    return result
  end
  """

  def new(modules, lua \\ Lua.new()) do
    lua = lua |> Lua.put_private(:modules, modules) |> Lua.load_api(__MODULE__)
    {_, lua} = Lua.eval!(lua, @require)
    lua
  end

  deflua load_module(name), state do
    case Map.fetch(Lua.get_private!(state, :modules), name) do
      {:ok, source} -> compile(state, name, source)
      :error -> {[nil], state}
    end
  end

  defp compile(lua, name, source) do
    chunk = "return function(...) " <> source <> "\nend"
    {[loader], lua} = Lua.eval!(lua, chunk, source: name, decode: false)
    {loader, lua} = Lua.encode!(lua, loader)
    {[loader], lua}
  rescue
    error in Lua.CompilerException ->
      {[nil, "error loading module '#{name}': " <> Exception.message(error)], lua}
  end
end
```

Use it like any other state:

```elixir
# use the loader
lua =
  ModuleLoader.new(%{
    "math2" => "return { double = function(x) return x * 2 end }"
  })

{[doubled], _lua} = Lua.eval!(lua, "return require('math2').double(21)")
```

This works with the default sandbox: `package`, `load` and the built-in
`require` stay off, and your store is the only source of modules. Instruction
limits (`:max_instructions`) count the module's work too. A missing module
raises `module 'x' not found`, a cycle raises `circular require of 'x'`, and
`pcall(require, name)` catches both. The cache is private to these lines, so
`package.loaded` does not list these modules.

To fall back to files, build the state with `require_from/1`, keep the built-in
function (`local from_disk = require`) before redefining it, and call
`from_disk(name)` where the loader is missing and there is no `problem`.

## Third-party libraries

A library works if it is pure Lua and stays inside what the sandbox allows.
Copy its `.lua` files, with their licence, into a directory of your own and
point `require` at it. A LuaRocks tree keeps pure-Lua files under
`share/lua/<version>/`, and that directory works the same way.

`vendor_dir` here holds `json.lua`:

```elixir
# vendored
paths = [vendor_dir, Path.join(vendor_dir, "?/init.lua")]
lua = Lua.new(sandbox: Lua.Sandbox.require_from(paths))

{[encoded], _lua} =
  Lua.eval!(lua, """
  local json = require("json")
  return json.encode({ name = "Ada" })
  """)
```

What does not work:

- **C modules** (lpeg, cjson). `require` reads Lua source only. The one
  exception is part of LuaFileSystem, which comes with a [file
  system](files.md).
- **Files and processes.** `io`, `os.remove` and `os.rename` work only on a
  [file system you give](files.md), and `os.execute` and `os.getenv` are
  unavailable by default (see the
  [sandboxing guide](sandboxing.md#choosing-what-a-script-can-call)). A library
  that only mentions them may load and fail later, when it calls one.

### Code written for Lua 5.1

This is a Lua 5.3 VM. `unpack` is there; several other 5.1 names are not.
Define the ones a library needs before requiring it:

```elixir
# shims
{_, lua} =
  Lua.eval!(Lua.new(), """
  table.getn = function(t) return #t end
  math.pow = function(a, b) return a ^ b end
  math.log10 = function(x) return math.log(x, 10) end
  string.gfind = string.gmatch
  """)

{results, _lua} = Lua.eval!(lua, "return table.getn({1, 2}), math.pow(2, 3), unpack({4, 5})")
```

`loadstring` is `load`, which is sandboxed by default. Allow it only if scripts
may compile code:

```elixir
# loadstring
lua = Lua.new(sandbox: Lua.Sandbox.allow("load"))
{_, lua} = Lua.eval!(lua, "loadstring = load")

{[answer], _lua} = Lua.eval!(lua, "return loadstring('return 6 * 7')()")
```

There is no `setfenv`, `getfenv` or `module`. Pass the environment to `load`
(`load(source, name, "t", env)`) and have modules return a table.

### What we tried

| Library | Version | Result |
| --- | --- | --- |
| [rxi/json.lua](https://github.com/rxi/json.lua) | 0.1.2 | Works unchanged: encode, decode, errors. |
| [inspect.lua](https://github.com/kikito/inspect.lua) | 3.1.3 | Works unchanged, including cycles and metatables. |
| [middleclass](https://github.com/kikito/middleclass) | 4.1.1 | Works unchanged: classes, inheritance, mixins. |
| [Penlight](https://github.com/lunarmodules/Penlight) | 1.14.0 | Loads without shims, see below. |

`pl.class` and the modules built on `pl.utils`, such as `tablex`, `stringx` and
`List`, load as they are:

```elixir
# penlight
lua = Lua.new(sandbox: Lua.Sandbox.require_from(penlight_dir))

{[joined], _lua} =
  Lua.eval!(lua, """
  local List = require("pl.List")
  return List({ 3, 1, 2 }):sorted():concat(",")
  """)
```

Functions that compile code, such as `utils.string_lambda` and
`template.substitute`, need `Lua.Sandbox.allow("load")` on top. `pl.path`,
`pl.dir`, `pl.file` and `pl.app` need LuaFileSystem and do not load, and
`pl.pretty.read` calls `debug.gethook`, which is unavailable. Other Penlight
modules were only loaded, or not tried.
