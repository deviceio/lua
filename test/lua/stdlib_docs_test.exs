defmodule Lua.StdlibDocsTest do
  use ExUnit.Case, async: true

  alias Lua.API.Help
  alias Lua.VM.Stdlib.DocExamples
  alias Lua.VM.Stdlib.Docs

  defmodule Hidden do
    @moduledoc false
    use Lua.API, scope: "string"

    @doc false
    deflua(len(_s), do: 0)
  end

  defmodule HiddenGlobal do
    @moduledoc false
    use Lua.API, docs: false

    deflua(type(_v), do: "x")
  end

  # A module with many functions, none of them documented.
  Module.create(
    Module.concat(__MODULE__, "LargeHidden"),
    quote do
      @moduledoc false
      use Lua.API, scope: "big"

      unquote_splicing(
        for i <- 1..2_000 do
          quote do
            @doc false
            deflua(unquote(:"f#{i}")(), do: 1)
          end
        end
      )
    end,
    __ENV__
  )

  # For every entry which says it differs or is partial, a script which is true
  # when it does.
  @claims %{
    "assert" => "return select(2, pcall(function() assert(false, 'm') end)) == 'm'",
    "collectgarbage" => """
    local before = collectgarbage('count') collectgarbage('stop')
    return before == 0 and collectgarbage('step') == 0 and collectgarbage('setpause', 1) == 0
      and collectgarbage('isrunning')
    """,
    "debug.gethook" => "local a, b, c = debug.gethook() return a == nil and b == '' and c == 0",
    "debug.getinfo" => """
    local function f() return debug.getinfo(1, 'n') end
    local i, main, of_f = f(), debug.getinfo(1), debug.getinfo(f)
    return i.func == nil and i.short_src == nil and i.nups == nil and i.istailcall == nil
      and i.linedefined == nil and of_f.linedefined == 0 and of_f.lastlinedefined == 0
      and main.what == 'Lua'
    """,
    "debug.getlocal" => "local x = 1 return debug.getlocal(1, 1) == nil",
    "debug.getmetatable" => "return debug.getmetatable('a') ~= nil and debug.getmetatable(io.stdin) == nil",
    "debug.getupvalue" => """
    local u = 7
    local name, value = debug.getupvalue(function() return u end, 1)
    return name == 'u' and value == 7 and debug.getupvalue(print, 1) == nil
    """,
    "debug.sethook" => "local n = 0 debug.sethook(function() n = n + 1 end, 'l') local x = 1 return n == 0",
    "debug.setlocal" => "local x = 1 debug.setlocal(1, 1, 2) return x == 1",
    "debug.setmetatable" => "debug.setmetatable(1, {__index = {a = 1}}) return debug.getmetatable(1) == nil",
    "debug.setupvalue" => """
    local u = 1
    local function f() return u end
    return debug.setupvalue(f, 1, 2) == 'u' and f() == 2 and debug.setupvalue(print, 1, 2) == nil
    """,
    "debug.traceback" => """
    local function running() return debug.traceback('m') end
    local trace = running()
    local a, b = debug.traceback('m'), debug.traceback('m', 5)
    return trace:find(':1:', 1, true) == nil and a == b
    """,
    "debug.upvalueid" => "local u = 1 return debug.upvalueid(function() return u end, 1) == nil",
    "error" => """
    local function f() error('m', 2) end
    local _, e = pcall(function()
      f()
    end)
    return e:find(':1:', 1, true) ~= nil
    """,
    "file:setvbuf" => "return io.tmpfile():setvbuf('anything') == true",
    "ipairs" => "return not pcall(ipairs, 'abc')",
    "lfs.attributes" => "local t = lfs.attributes('a') return t.mode == 'file' and t.size == 2 and t.ino == nil",
    "lfs.currentdir" => "return lfs.currentdir() == '/'",
    "lfs.dir" => "return lfs.dir('/') ~= nil",
    "lfs.mkdir" => "return lfs.mkdir('n') == true",
    "lfs.rmdir" => "return lfs.mkdir('n') and lfs.rmdir('n')",
    "load" => """
    X = 1
    local _, message = load('return +', 'name')
    return load('return X', 'c', 'b', nil)() == 1 and not message:find('name', 1, true)
      and message:find('\\n') ~= nil and not pcall(load, function() error('reader') end)
    """,
    "math.random" => "math.randomseed(1) return math.random(1, 1000000) ~= nil",
    "math.randomseed" => "math.randomseed(1) local a = math.random() math.randomseed(1) return a == math.random()",
    "os.clock" => "return os.clock() >= 0",
    "os.date" => """
    return os.date('%e %z %Q', 0) == '%e %z %Q' and os.date('!%F', 0) == '%F'
      and os.date('%c', 0):find('Jan 01', 1, true) ~= nil and os.date('%H', 0) == '00'
    """,
    "os.difftime" => "return os.difftime(2) == 2",
    "os.setlocale" => "return os.setlocale('en_US.UTF-8') == nil and os.setlocale('C') == 'C'",
    "os.time" => """
    local t = {year = 2020, month = 14, day = 1, isdst = true}
    local n = os.time(t)
    return t.month == 14 and n == os.time({year = 2021, month = 2, day = 1})
    """,
    "os.time_ms" => "return math.type(os.time_ms()) == 'integer'",
    "os.time_us" => "return math.type(os.time_us()) == 'integer'",
    "os.tmpname" => "return io.open(os.tmpname()) ~= nil",
    "package.loaded" => "return package.loaded._G == nil and package.loaded.string == string",
    "package.path" => "package.preload = {} package.path = '/?' return not pcall(require, 'a')",
    "package.searchers" => "return #package.searchers == 2",
    "pairs" => """
    local t = setmetatable({a = 1}, {__pairs = function() error('called') end})
    return (pcall(pairs, t))
    """,
    "require" => "package.path = '/?' return not pcall(require, 'a')",
    "setmetatable" => """
    local called = false
    setmetatable({}, {__gc = function() called = true end})
    collectgarbage()
    return not called
    """,
    "string.format" => """
    return string.format('%.3d', 5) == '5' and string.format('%05.3d', 5) == '00005'
      and string.format('%#x %#o', 255, 8) == 'ff 10' and not pcall(string.format, '%.2a', 1.5)
      and string.format('%s', setmetatable({}, {__tostring = function() return 'T' end})) == 'table'
      and not pcall(string.format, '%c', 256)
    """,
    "string.lower" => "return string.lower('\\u{C9}') == '\\u{E9}'",
    "string.upper" => "return string.upper('\\u{E9}') == '\\u{C9}'",
    "table.sort" => "return pcall(table.sort, {3, 1, 2, 5, 4}, function() return true end)",
    "tostring" => """
    local named = tostring(setmetatable({}, {__name = 'N'}))
    local odd = tostring(setmetatable({}, {__tostring = function() return {} end}))
    return named:find('^table:') ~= nil and odd ~= nil
    """,
    "unpack" => "return unpack({1}) == 1",
    "xpcall" => """
    local ok, e = xpcall(function() error('first') end, function() error('second') end)
    local _, a, b = xpcall(function() error() end, function() return 1, 2 end)
    return not ok and e:find('first', 1, true) ~= nil and a == 1 and b == 2
    """
  }

  # A call for each signature, by the name and the arguments it is written with.
  @calls %{
    "assert" => ["assert(true, 'm')"],
    "collectgarbage" => ["collectgarbage('count')"],
    "error" => ["pcall(error, 'm', 1)"],
    "getmetatable" => ["getmetatable('s')"],
    "ipairs" => ["ipairs({})"],
    "load" => ["load('return 1', 'c', 't', {})"],
    "next" => ["next({a = 1}, nil)"],
    "pairs" => ["pairs({})"],
    "pcall" => ["pcall(type, 1)"],
    "print" => ["print()"],
    "rawequal" => ["rawequal(1, 1)"],
    "rawget" => ["rawget({}, 1)"],
    "rawlen" => ["rawlen({})"],
    "rawset" => ["rawset({}, 1, 2)"],
    "require" => ["package.preload.m = function() return 1 end require('m')"],
    "select" => ["select('#', 1)"],
    "setmetatable" => ["setmetatable({}, {})"],
    "tonumber" => ["tonumber('ff', 16)"],
    "tostring" => ["tostring(1)"],
    "type" => ["type(1)"],
    "unpack" => ["unpack({1}, 1, 1)"],
    "xpcall" => ["xpcall(type, print, 1)"],
    "string.byte" => ["string.byte('ab', 1, 2)"],
    "string.char" => ["string.char(65)"],
    "string.find" => ["string.find('ab', 'b', 1, true)"],
    "string.format" => ["string.format('%d', 1)"],
    "string.gmatch" => ["string.gmatch('ab', '.')"],
    "string.gsub" => ["string.gsub('ab', '.', 'x', 1)"],
    "string.len" => ["string.len('a')"],
    "string.lower" => ["string.lower('A')"],
    "string.match" => ["string.match('ab', 'b', 1)"],
    "string.pack" => ["string.pack('i4', 1)"],
    "string.packsize" => ["string.packsize('i4')"],
    "string.rep" => ["string.rep('a', 2, ',')"],
    "string.reverse" => ["string.reverse('ab')"],
    "string.sub" => ["string.sub('ab', 1, 2)"],
    "string.unpack" => ["string.unpack('i1', 'a', 1)"],
    "string.upper" => ["string.upper('a')"],
    "table.concat" => ["table.concat({1, 2}, ',', 1, 2)"],
    "table.insert" => ["table.insert({}, 1)", "table.insert({}, 1, 2)"],
    "table.move" => ["table.move({1}, 1, 1, 2, {})"],
    "table.pack" => ["table.pack(1)"],
    "table.remove" => ["table.remove({1}, 1)"],
    "table.sort" => ["table.sort({2, 1}, function(a, b) return a < b end)"],
    "table.unpack" => ["table.unpack({1}, 1, 1)"],
    "math.abs" => ["math.abs(-1)"],
    "math.acos" => ["math.acos(1)"],
    "math.asin" => ["math.asin(1)"],
    "math.atan" => ["math.atan(1, 2)"],
    "math.ceil" => ["math.ceil(1.5)"],
    "math.cos" => ["math.cos(1)"],
    "math.deg" => ["math.deg(1)"],
    "math.exp" => ["math.exp(1)"],
    "math.floor" => ["math.floor(1.5)"],
    "math.fmod" => ["math.fmod(5, 2)"],
    "math.log" => ["math.log(8, 2)"],
    "math.max" => ["math.max(1, 2)"],
    "math.min" => ["math.min(1, 2)"],
    "math.modf" => ["math.modf(1.5)"],
    "math.rad" => ["math.rad(1)"],
    "math.random" => ["math.random()", "math.random(2)", "math.random(1, 2)"],
    "math.randomseed" => ["math.randomseed(1)"],
    "math.sin" => ["math.sin(1)"],
    "math.sqrt" => ["math.sqrt(1)"],
    "math.tan" => ["math.tan(1)"],
    "math.tointeger" => ["math.tointeger(1.0)"],
    "math.type" => ["math.type(1)"],
    "math.ult" => ["math.ult(1, 2)"],
    "utf8.char" => ["utf8.char(65)"],
    "utf8.codepoint" => ["utf8.codepoint('ab', 1, 2)"],
    "utf8.codes" => ["utf8.codes('ab')"],
    "utf8.len" => ["utf8.len('ab', 1, 2)"],
    "utf8.offset" => ["utf8.offset('ab', 2, 1)"],
    "os.clock" => ["os.clock()"],
    "os.date" => ["os.date('*t', 0)"],
    "os.difftime" => ["os.difftime(2, 1)"],
    "os.getenv" => ["os.getenv('HOME')"],
    "os.remove" => ["os.remove('a')"],
    "os.rename" => ["os.rename('b', 'c')"],
    "os.setlocale" => ["os.setlocale('C', 'all')"],
    "os.time" => ["os.time({year = 2000, month = 1, day = 1})"],
    "os.time_ms" => ["os.time_ms()"],
    "os.time_us" => ["os.time_us()"],
    "os.tmpname" => ["os.tmpname()"],
    "debug.getinfo" => ["debug.getinfo(1, 'S')"],
    "debug.getlocal" => ["debug.getlocal(1, 1)"],
    "debug.getmetatable" => ["debug.getmetatable('a')"],
    "debug.getupvalue" => ["local u = 1 debug.getupvalue(function() return u end, 1)"],
    "debug.gethook" => ["debug.gethook()"],
    "debug.sethook" => ["debug.sethook()"],
    "debug.setlocal" => ["debug.setlocal(1, 1, 1)"],
    "debug.setmetatable" => ["debug.setmetatable({}, {})"],
    "debug.setupvalue" => ["local u = 1 debug.setupvalue(function() return u end, 1, 2)"],
    "debug.traceback" => ["debug.traceback('m', 1)"],
    "debug.upvalueid" => ["local u = 1 debug.upvalueid(function() return u end, 1)"],
    "io.close" => ["io.close(io.tmpfile())"],
    "io.flush" => ["io.flush()"],
    "io.input" => ["io.input('a')"],
    "io.lines" => ["for _ in io.lines('a') do end"],
    "io.open" => ["assert(io.open('a', 'r'))"],
    "io.output" => ["io.output('o')"],
    "io.read" => ["io.read('l')"],
    "io.tmpfile" => ["assert(io.tmpfile())"],
    "io.type" => ["io.type(io.stdin)"],
    "io.write" => ["io.write('x')"],
    "file:close" => ["io.open('a'):close()"],
    "file:flush" => ["io.tmpfile():flush()"],
    "file:lines" => ["io.open('a'):lines('l')"],
    "file:read" => ["io.open('a'):read('a')"],
    "file:seek" => ["io.open('a'):seek('set', 0)"],
    "file:setvbuf" => ["io.tmpfile():setvbuf('no', 1)"],
    "file:write" => ["io.tmpfile():write('x')"],
    "lfs.attributes" => ["lfs.attributes('a', 'mode')"],
    "lfs.currentdir" => ["lfs.currentdir()"],
    "lfs.dir" => ["for _ in lfs.dir('/') do end"],
    "lfs.mkdir" => ["lfs.mkdir('d')"],
    "lfs.rmdir" => ["lfs.rmdir('e')"]
  }

  # Every name a script can reach: the globals, what is in a library, and the
  # methods of files. A library table itself has no entry.
  @walk """
  local names, libraries = {}, {string = 1, table = 1, math = 1, os = 1, io = 1, debug = 1,
    utf8 = 1, package = 1, lfs = 1, help = 1}
  for name, value in pairs(_G) do
    if libraries[name] and type(value) == "table" then
      for key in pairs(value) do names[#names + 1] = name .. "." .. key end
    elseif not libraries[name] then
      names[#names + 1] = name
    end
  end
  if type(io) == "table" and type(io.stdin) == "userdata" then
    for key in pairs(getmetatable(io.stdin) and getmetatable(io.stdin).__index or {}) do
      names[#names + 1] = "file:" .. key
    end
  end
  return names
  """

  defp with_files, do: Lua.new(sandbox: Lua.Sandbox.files(Lua.Sandbox.trusted(), %{"/a" => "1\n", "/e/f" => ""}))

  defp docs(lua), do: Map.new(Lua.docs(lua), &{&1.name, &1})

  defp reachable(lua) do
    {[names], _} = Lua.eval!(lua, @walk)
    Enum.map(names, &elem(&1, 1))
  end

  describe "what a script can reach" do
    for {label, lua} <- [
          default: quote(do: Lua.new()),
          open: quote(do: Lua.new(sandboxed: [])),
          files: quote(do: with_files())
        ] do
      test "has an entry in the #{label} state" do
        lua = unquote(lua)

        # `_ENV`, `file` and `loadstring` are there by accident, and have no entry.
        assert reachable(lua) -- ["_ENV", "file", "loadstring" | Map.keys(docs(lua))] == []
      end
    end

    test "includes the methods of files" do
      assert "file:read" in reachable(with_files())
    end
  end

  describe "signatures" do
    test "every function that can be called has a call for each" do
      lua = with_files()

      for %{source: :stdlib, status: :available, name: name, signatures: signatures} <- Lua.docs(lua),
          Docs.entries()[name].constant? == false do
        calls = Map.get(@calls, name, [])
        assert length(calls) == length(signatures), "#{name} needs a call for each signature"

        for call <- calls do
          assert {:ok, _, _} = Lua.eval(lua, call), "#{name}: #{call}"
        end
      end
    end

    test "do what an entry claims" do
      claimed =
        for {name, %{missing?: false, compatibility: compatibility}} <- Docs.entries(),
            compatibility[:differs] || compatibility[:partial],
            do: name

      assert Enum.sort(claimed) == Enum.sort(Map.keys(@claims))

      false_claims =
        for {name, claim} <- @claims, with_files() |> Lua.eval!(claim) |> elem(0) != [true], do: name

      assert false_claims == []
    end

    test "are written as the manual writes them" do
      assert %{signatures: [%{signature: "string.sub(s, i [, j])", params: params}]} = docs(Lua.new())["string.sub"]
      assert Enum.map(params, &{&1.name, &1.optional?}) == [{"s", false}, {"i", false}, {"j", true}]
      assert [%{signature: "math.pi", params: []}] = docs(Lua.new())["math.pi"].signatures
    end
  end

  describe "status" do
    test "says what the default sandbox closes, and what needs a filesystem" do
      docs = docs(Lua.new())

      assert %{status: :sandboxed, compatibility: %{default_sandbox: :blocked}} = docs["os.getenv"]
      assert %{status: :sandboxed, compatibility: %{filesystem: true}} = docs["io.open"]
      assert %{status: :unavailable} = docs["lfs.dir"]
      assert %{status: :unavailable} = docs["file:read"]
      assert %{status: :unavailable} = docs["coroutine.create"]
      assert %{status: :unavailable} = docs["dofile"]
      assert %{status: :unavailable} = docs["os.exit"]
      assert %{status: :unavailable} = docs["io.popen"]
      assert %{status: :sandboxed, compatibility: %{default_sandbox: :blocked}} = docs["package.path"]
      assert %{status: :available, source: :stdlib} = docs["string.len"]

      open = docs(Lua.new(sandboxed: []))
      assert %{status: :unavailable} = open["io.open"]
      assert %{status: :available} = open["os.getenv"]

      files = docs(with_files())
      assert %{status: :available} = files["io.open"]
      assert %{status: :available} = files["file:read"]
      assert %{status: :available} = files["lfs.dir"]
      assert %{status: :available} = files["os.tmpname"]
    end

    test "marks exactly what needs a filesystem" do
      without = docs(Lua.new(sandbox: Lua.Sandbox.trusted()))

      for {name, %{status: status, compatibility: compatibility}} <- docs(with_files()) do
        assert {name, without[name].status != status} == {name, compatibility[:filesystem] == true}
      end
    end

    test "closes the methods of files with their library" do
      docs = docs(Lua.sandbox(with_files(), [:io]))
      assert %{status: :sandboxed} = docs["file:read"]

      {_, lua} = Lua.eval!(with_files(), "io = nil")
      assert %{status: :removed} = docs(lua)["file:read"]
    end

    test "follows Lua.sandbox/2, for a function and for a library" do
      assert %{status: :sandboxed} = docs(Lua.sandbox(Lua.new(), [:string, :len]))["string.len"]
      assert %{status: :sandboxed} = docs(Lua.sandbox(Lua.new(), [:math]))["math.floor"]
    end

    test "knows a closed function after the state is sent to another process" do
      lua = Lua.sandbox(Lua.new(), [:string, :len])

      assert %{status: :sandboxed} = Task.await(Task.async(fn -> docs(lua)["string.len"] end))
    end

    test "a function the host puts where a closed one was is not called closed" do
      lua = Lua.set!(Lua.new(), [:os, :getenv], fn _args -> raise Lua.RuntimeException, "os.getenv(_) is sandboxed" end)

      refute docs(lua)["os.getenv"].status == :sandboxed
    end

    test "says a removed name is removed" do
      {_, lua} = Lua.eval!(Lua.new(), "string.len = nil")

      assert %{status: :removed} = docs(lua)["string.len"]
    end

    test "tells the host's function from a script's" do
      lua = Lua.set!(Lua.new(), [:os, :exit], fn _ -> [] end)
      assert %{source: :host, status: :available, compatibility: %{}, summary: summary} = docs(lua)["os.exit"]
      assert summary == "A function of the host was put under this name."

      for code <- [
            "string.len = function() end",
            "string.len = string.upper",
            "string.len = string.gmatch('a', 'a')"
          ] do
        {_, lua} = Lua.eval!(Lua.new(), code)
        assert %{source: :script, status: :available} = docs(lua)["string.len"]
        assert Enum.filter(Lua.docs(lua), &(&1.source == :host)) == []
      end
    end

    test "leaves out a name an API overrides and hides" do
      lua = Lua.new() |> Lua.load_api(Hidden) |> Lua.load_api(HiddenGlobal) |> Lua.load_api(Help)
      docs = docs(lua)

      refute Map.has_key?(docs, "string.len")
      refute Map.has_key?(docs, "type")
      assert %{source: :stdlib} = docs["string.sub"]
      assert {[nil, nil], _} = Lua.eval!(lua, "return help.get('string.len'), help.get('type')")

      closed = docs(Lua.sandbox(lua, [:string, :len]))
      refute Map.has_key?(closed, "string.len")
    end

    test "looks at the methods files have now" do
      {_, lua} =
        Lua.eval!(with_files(), "local m = getmetatable(io.stdin).__index m.read = nil m.write = print")

      docs = docs(lua)

      assert %{status: :removed} = docs["file:read"]
      assert %{status: :available, source: :script} = docs["file:write"]
      assert %{status: :available, source: :stdlib} = docs["file:seek"]
    end

    test "says a constant was changed when its value does not say who did" do
      lua = Lua.set!(Lua.new(), [:math, :pi], fn _ -> [7] end)
      assert %{source: :host, signatures: [%{signature: "math.pi(...)"}]} = docs(lua)["math.pi"]

      lua = Lua.set!(Lua.new(), [:math, :pi], 3)
      assert %{source: :stdlib, signatures: [%{signature: "math.pi"}], doc: doc} = docs(lua)["math.pi"]
      assert doc =~ "put its own"

      {_, lua} = Lua.eval!(Lua.new(), "math.floor = 3")
      assert %{source: :stdlib, signatures: [%{signature: "math.floor"}]} = docs(lua)["math.floor"]

      {_, lua} = Lua.eval!(with_files(), "io.stdin = io.stdout")
      assert %{source: :stdlib} = docs(lua)["io.stdin"]

      lua = Lua.set_lua_paths(Lua.new(sandboxed: []), "./?.lua")
      assert %{source: :stdlib} = docs(lua)["package.path"]
    end

    test "leaves a host to filter to its own functions" do
      assert Enum.filter(Lua.docs(Lua.new()), &(&1.source == :host)) == []
    end
  end

  describe "examples" do
    test "are there for every function and constant the library has" do
      missing = for {name, %{missing?: true}} <- Docs.entries(), do: name
      present = Map.keys(Docs.entries()) -- missing

      # Where something else does the job of what is not there, it is shown.
      assert Enum.sort(DocExamples.names()) == Enum.sort(present ++ ["dofile", "loadfile", "os.exit"])
    end

    test "are short, and print what they say" do
      docs = docs(Lua.new())

      for name <- DocExamples.names() do
        example = DocExamples.get(name)
        assert length(String.split(example, "\n", trim: true)) <= 6, "#{name} is too long"

        expected = for [_, line] <- Regex.scan(~r/-->(.*)$/m, example), do: words(line)
        assert expected != [], "#{name} says nothing of its result"

        output = ExUnit.CaptureIO.capture_io(fn -> Lua.eval!(state_for(docs[name]), example) end)
        assert {name, Enum.map(String.split(output, "\n", trim: true), &words/1)} == {name, expected}
      end
    end

    test "are what help.get and Lua.docs/1 give" do
      lua = Lua.load_api(Lua.new(), Help)

      assert {[example], _} = Lua.eval!(lua, "return help.get('string.len').examples[1]")
      assert example == DocExamples.get("string.len")
      assert [^example] = docs(lua)["string.len"].examples
      assert {[nil], _} = Lua.eval!(lua, "return help.search('string.len')[1].examples")
    end

    test "do not follow a name that holds something else" do
      lua = Lua.set!(Lua.new(), [:string, :len], fn _ -> [0] end)

      assert docs(lua)["string.len"].examples == []
    end

    # `state_for/1` opens everything for a name a new state does not have, so an
    # example which needs that must say so.
    test "an example a new state cannot run says what the host has to allow" do
      new_state = Lua.new(sandbox: Lua.Sandbox.files(%{}))

      needing =
        for doc <- Lua.docs(Lua.new()), doc.source == :stdlib, doc.status != :sandboxed, example <- doc.examples do
          try do
            ExUnit.CaptureIO.with_io(:stderr, fn ->
              ExUnit.CaptureIO.capture_io(fn -> Lua.eval!(new_state, example) end)
            end)

            nil
          rescue
            error in Lua.RuntimeException ->
              assert Exception.message(error) =~ "is sandboxed", "#{doc.name}: #{Exception.message(error)}"
              assert example =~ "the\n-- host allows it", doc.name
              doc.name
          end
        end

      assert Enum.reject(needing, &is_nil/1) == ["dofile", "loadfile"]
    end
  end

  # The default state where it can call the name, and one that allows it otherwise.
  defp state_for(%{status: :available}), do: Lua.new()

  defp state_for(%{compatibility: %{filesystem: true}}),
    do: Lua.new(sandbox: Lua.Sandbox.files(Lua.Sandbox.trusted(), %{}))

  defp state_for(_doc), do: Lua.new(sandboxed: [])

  defp words(line), do: line |> String.split() |> Enum.join(" ")

  describe "help" do
    setup do
      %{lua: Lua.load_api(Lua.new(), Help)}
    end

    test "answers for a built-in", %{lua: lua} do
      assert {["available", "stdlib", "string.format(formatstring, ...)", differs], _} =
               Lua.eval!(lua, """
               local f = help.get("string.format")
               return f.status, f.source, f.signatures[1].signature, f.compatibility.differs
               """)

      assert differs =~ "__tostring"
    end

    test "answers for what the library does not have", %{lua: lua} do
      assert {["unavailable", doc], _} =
               Lua.eval!(lua, "local f = help.get('coroutine.create') return f.status, f.doc")

      assert doc =~ "Creates a coroutine"
    end

    test "gives only the name and status of a closed one", %{lua: lua} do
      assert {["sandboxed", nil], _} = Lua.eval!(lua, "local f = help.get('io.open') return f.status, f.doc")
    end

    test "reads one name without walking what a module hides" do
      reductions = fn api ->
        lua = Lua.new() |> Lua.load_api(api) |> Lua.load_api(Help)
        {:reductions, before} = Process.info(self(), :reductions)
        Lua.eval!(lua, "return help.get('string.len'), help.get('big.f1')")
        {:reductions, now} = Process.info(self(), :reductions)
        now - before
      end

      assert reductions.(Module.concat(__MODULE__, "LargeHidden")) < 2 * reductions.(Hidden) + 2_000
    end

    test "charges a search for all it looks at and returns" do
      lua = Lua.load_api(Lua.new(max_instructions: 2_000), Help)

      assert {[true, false, false], _} =
               Lua.eval!(lua, """
               return (pcall(help.get, "string.format")), (pcall(help.search)), (pcall(help.search, "zzzz"))
               """)
    end
  end
end
