defmodule Lua.VM.Stdlib.DocExamples do
  @moduledoc false
  # One example for each entry of the standard library, by the name a script
  # writes: at most six lines, which run as they are. Each `-->` comment is a
  # line the example prints, in order, and the tests compare them.
  #
  # Of what the library does not have there is an example only where something
  # else does the job.

  @examples %{
    "_G" => ~S"""
    answer = 42
    print(_G.answer, _G["answer"]) --> 42 42
    """,
    "_VERSION" => ~S"""
    print(_VERSION) --> Lua 5.3
    """,
    "assert" => ~S"""
    local n = assert(tonumber("10"), "not a number")
    print(n) --> 10
    print(pcall(assert, false, "disk full")) --> false disk full
    """,
    "collectgarbage" => ~S"""
    local kilobytes = collectgarbage("count")
    print(kilobytes >= 0) --> true
    """,
    "debug.gethook" => ~S"""
    local hook = debug.gethook()
    print(hook) --> nil
    """,
    "debug.getinfo" => ~S"""
    local function greet(name)
      return "hello " .. name
    end
    local info = debug.getinfo(greet, "S")
    print(info.what, info.linedefined, info.lastlinedefined) --> Lua 1 3
    """,
    "debug.getlocal" => ~S"""
    local x = 1
    print(debug.getlocal(1, 1)) --> nil
    """,
    "debug.getmetatable" => ~S"""
    local t = setmetatable({}, {__metatable = "locked", __name = "Point"})
    print(getmetatable(t)) --> locked
    print(debug.getmetatable(t).__name) --> Point
    """,
    "debug.getupvalue" => ~S"""
    local count = 7
    local function read() return count end
    print(debug.getupvalue(read, 1)) --> count 7
    """,
    "debug.sethook" => ~S"""
    local calls = 0
    debug.sethook(function() calls = calls + 1 end, "c")
    print("ran") --> ran
    print(calls) --> 0
    """,
    "debug.setlocal" => ~S"""
    local x = 1
    debug.setlocal(1, 1, 2)
    print(x) --> 1
    """,
    "debug.setmetatable" => ~S"""
    local t = {}
    debug.setmetatable(t, {__index = function() return "none" end})
    print(t.color) --> none
    """,
    "debug.setupvalue" => ~S"""
    local count = 1
    local function read() return count end
    debug.setupvalue(read, 1, 5)
    print(read()) --> 5
    """,
    "debug.traceback" => ~S"""
    local report = debug.traceback("something failed")
    print(report:match("^[^\n]+")) --> something failed
    """,
    "debug.upvalueid" => ~S"""
    local count = 1
    local function read() return count end
    print(debug.upvalueid(read, 1)) --> nil
    """,
    "dofile" => ~S"""
    -- There is no dofile. load compiles source you hold as a string.
    local chunk = assert(load("return 6 * 7"))
    print(chunk()) --> 42
    """,
    "error" => ~S"""
    local ok, e = pcall(error, "out of stock", 0)
    print(ok, e) --> false out of stock
    local _, t = pcall(error, {code = 404})
    print(t.code) --> 404
    """,
    "file:close" => ~S"""
    local f = io.open("notes.txt", "w")
    f:close()
    print(io.type(f)) --> closed file
    """,
    "file:flush" => ~S"""
    local f = io.open("log.txt", "w")
    f:write("started")
    f:flush()
    print(io.open("log.txt"):read("a")) --> started
    """,
    "file:lines" => ~S"""
    local f = io.open("list.txt", "w+")
    f:write("apple\npear\n")
    f:seek("set")
    for line in f:lines() do print(line) end
    --> apple
    --> pear
    """,
    "file:read" => ~S"""
    local f = io.open("data.txt", "w+")
    f:write("12 apples\n")
    f:seek("set")
    print(f:read("n", "l")) --> 12  apples
    """,
    "file:seek" => ~S"""
    local f = io.open("data.txt", "w+")
    f:write("hello world")
    print(f:seek("end")) --> 11
    f:seek("set", 6)
    print(f:read("a")) --> world
    """,
    "file:setvbuf" => ~S"""
    local f = io.open("log.txt", "w")
    print(f:setvbuf("line")) --> true
    """,
    "file:write" => ~S"""
    local f = io.open("out.txt", "w")
    f:write("total: ", 3, "\n")
    f:close()
    print(io.open("out.txt"):read("l")) --> total: 3
    """,
    "getmetatable" => ~S"""
    print(getmetatable("abc").__index == string) --> true
    print(getmetatable({})) --> nil
    """,
    "io.close" => ~S"""
    local f = io.open("notes.txt", "w")
    io.close(f)
    print(io.type(f)) --> closed file
    """,
    "io.flush" => ~S"""
    io.write("working...\n")
    io.flush()
    --> working...
    """,
    "io.input" => ~S"""
    local f = io.open("in.txt", "w")
    f:write("first line\n")
    f:close()
    io.input("in.txt")
    print(io.read()) --> first line
    """,
    "io.lines" => ~S"""
    local f = io.open("names.txt", "w")
    f:write("ada\ngrace\n")
    f:close()
    for name in io.lines("names.txt") do print(name) end
    --> ada
    --> grace
    """,
    "io.open" => ~S"""
    local f = io.open("greeting.txt", "w")
    f:write("hi")
    f:close()
    print(io.open("greeting.txt", "r"):read("a")) --> hi
    print(io.open("missing.txt") == nil) --> true
    """,
    "io.output" => ~S"""
    io.output("report.txt")
    io.write("done")
    io.close()
    io.output(io.stdout)
    print(io.open("report.txt"):read("a")) --> done
    """,
    "io.read" => ~S"""
    local f = io.open("in.txt", "w")
    f:write("42\napples\n")
    f:close()
    io.input("in.txt")
    print(io.read("n", "l", "l")) --> 42  apples
    """,
    "io.stderr" => ~S"""
    -- Goes to the host's standard error, not to its standard output.
    io.stderr:write("warning: low disk\n")
    print(io.type(io.stderr)) --> file
    """,
    "io.stdin" => ~S"""
    print(io.type(io.stdin)) --> file
    """,
    "io.stdout" => ~S"""
    io.stdout:write("done\n") --> done
    """,
    "io.tmpfile" => ~S"""
    local f = io.tmpfile()
    f:write("scratch")
    f:seek("set")
    print(f:read("a")) --> scratch
    """,
    "io.type" => ~S"""
    local f = io.tmpfile()
    print(io.type(f), io.type("text")) --> file nil
    f:close()
    print(io.type(f)) --> closed file
    """,
    "io.write" => ~S"""
    io.write("total: ", 3, "\n") --> total: 3
    """,
    "ipairs" => ~S"""
    for i, fruit in ipairs({"apple", "pear"}) do
      print(i, fruit)
    end
    --> 1 apple
    --> 2 pear
    """,
    "lfs.attributes" => ~S"""
    io.open("a.txt", "w"):write("hello"):close()
    print(lfs.attributes("a.txt", "mode")) --> file
    print(lfs.attributes("a.txt").size) --> 5
    """,
    "lfs.currentdir" => ~S"""
    print(lfs.currentdir()) --> /
    """,
    "lfs.dir" => ~S"""
    lfs.mkdir("logs")
    io.open("logs/today.txt", "w"):close()
    for name in lfs.dir("logs") do
      if name ~= "." and name ~= ".." then print(name) end --> today.txt
    end
    """,
    "lfs.mkdir" => ~S"""
    print(lfs.mkdir("reports")) --> true
    print(lfs.attributes("reports", "mode")) --> directory
    """,
    "lfs.rmdir" => ~S"""
    lfs.mkdir("old")
    print(lfs.rmdir("old")) --> true
    print(lfs.attributes("old") == nil) --> true
    """,
    "load" => ~S"""
    local add = load("local a, b = ... return a + b")
    print(add(2, 3)) --> 5
    local env = {x = 10}
    print(load("return x * 2", "chunk", "t", env)()) --> 20
    """,
    "loadfile" => ~S"""
    -- There is no loadfile. load compiles source you hold as a string.
    local chunk = assert(load("return 6 * 7"))
    print(chunk()) --> 42
    """,
    "math.abs" => ~S"""
    print(math.abs(-7), math.abs(2.5)) --> 7 2.5
    """,
    "math.acos" => ~S"""
    print(math.deg(math.acos(0))) --> 90.0
    """,
    "math.asin" => ~S"""
    print(math.deg(math.asin(1))) --> 90.0
    """,
    "math.atan" => ~S"""
    print(math.deg(math.atan(1, 1))) --> 45.0
    """,
    "math.ceil" => ~S"""
    print(math.ceil(3.2), math.ceil(-3.2)) --> 4 -3
    """,
    "math.cos" => ~S"""
    print(math.cos(0), math.cos(math.pi)) --> 1.0 -1.0
    """,
    "math.deg" => ~S"""
    print(math.deg(math.pi)) --> 180.0
    """,
    "math.exp" => ~S"""
    print(math.exp(0)) --> 1.0
    print(math.log(math.exp(2))) --> 2.0
    """,
    "math.floor" => ~S"""
    print(math.floor(3.8), math.floor(-3.2)) --> 3 -4
    """,
    "math.fmod" => ~S"""
    print(math.fmod(7, 3), math.fmod(-7, 3)) --> 1 -1
    """,
    "math.huge" => ~S"""
    local lowest = math.huge
    for _, price in ipairs({30, 12, 25}) do lowest = math.min(lowest, price) end
    print(lowest) --> 12
    """,
    "math.log" => ~S"""
    print(math.log(1)) --> 0.0
    print(math.log(8, 2), math.log(1000, 10)) --> 3.0 3.0
    """,
    "math.max" => ~S"""
    print(math.max(3, 9, 4)) --> 9
    """,
    "math.maxinteger" => ~S"""
    print(math.maxinteger) --> 9223372036854775807
    """,
    "math.min" => ~S"""
    print(math.min(3, 9, 4)) --> 3
    """,
    "math.mininteger" => ~S"""
    print(math.mininteger) --> -9223372036854775808
    """,
    "math.modf" => ~S"""
    print(math.modf(3.75)) --> 3.0 0.75
    """,
    "math.pi" => ~S"""
    local radius = 2
    print(string.format("%.2f", math.pi * radius ^ 2)) --> 12.57
    """,
    "math.rad" => ~S"""
    print(math.rad(180) == math.pi) --> true
    """,
    "math.random" => ~S"""
    local die = math.random(1, 6)
    print(die >= 1 and die <= 6) --> true
    local share = math.random()
    print(share >= 0 and share < 1) --> true
    """,
    "math.randomseed" => ~S"""
    math.randomseed(42)
    local first = math.random(1, 100)
    math.randomseed(42)
    print(math.random(1, 100) == first) --> true
    """,
    "math.sin" => ~S"""
    print(math.sin(math.rad(90))) --> 1.0
    """,
    "math.sqrt" => ~S"""
    print(math.sqrt(16)) --> 4.0
    """,
    "math.tan" => ~S"""
    print(string.format("%.2f", math.tan(math.rad(45)))) --> 1.00
    """,
    "math.tointeger" => ~S"""
    print(math.tointeger(8.0), math.tointeger(8.5)) --> 8 nil
    """,
    "math.type" => ~S"""
    print(math.type(1), math.type(1.0), math.type("1")) --> integer float nil
    """,
    "math.ult" => ~S"""
    print(math.ult(1, 2), math.ult(-1, 1)) --> true false
    """,
    "next" => ~S"""
    local t = {"a"}
    print(next(t)) --> 1 a
    print(next({}) == nil) --> true
    """,
    "os.clock" => ~S"""
    local start = os.clock()
    for i = 1, 1000 do end
    print(os.clock() >= start) --> true
    """,
    "os.date" => ~S"""
    print(os.date("!%Y-%m-%d", 0)) --> 1970-01-01
    print(os.date("!%e %B, day %j", 0)) -->  1 January, day 001
    print(os.date("!*t", 86400).day) --> 2
    """,
    "os.difftime" => ~S"""
    local start = os.time({year = 2024, month = 1, day = 1})
    local stop = os.time({year = 2024, month = 1, day = 2})
    print(os.difftime(stop, start)) --> 86400.0
    """,
    "os.exit" => ~S"""
    -- A script cannot end the program. Raise an error to stop early.
    local ok, e = pcall(error, "no input", 0)
    print(ok, e) --> false no input
    """,
    "os.getenv" => ~S"""
    print(os.getenv("NO_SUCH_VARIABLE")) --> nil
    """,
    "os.remove" => ~S"""
    io.open("old.txt", "w"):close()
    print(os.remove("old.txt")) --> true
    print(io.open("old.txt") == nil) --> true
    """,
    "os.rename" => ~S"""
    io.open("draft.txt", "w"):close()
    print(os.rename("draft.txt", "final.txt")) --> true
    print(io.open("final.txt") ~= nil) --> true
    """,
    "os.setlocale" => ~S"""
    print(os.setlocale()) --> C
    print(os.setlocale("en_US.UTF-8")) --> nil
    """,
    "os.time" => ~S"""
    local first = os.time({year = 2024, month = 1, day = 1})
    print(os.time({year = 2024, month = 1, day = 2}) - first) --> 86400
    -- A field out of range is carried over, and the table is put right.
    local date = {year = 2024, month = 1, day = 32}
    os.time(date)
    print(date.month, date.day) --> 2 1
    """,
    "os.time_ms" => ~S"""
    local start = os.time_ms()
    print(os.time_ms() >= start) --> true
    """,
    "os.time_us" => ~S"""
    local start = os.time_us()
    print(os.time_us() >= start) --> true
    """,
    "os.tmpname" => ~S"""
    local name = os.tmpname()
    print(type(name)) --> string
    """,
    "package.config" => ~S"""
    print(package.config:sub(1, 1)) --> /
    """,
    "package.loaded" => ~S"""
    print(package.loaded.string == string) --> true
    """,
    "package.path" => ~S"""
    print(type(package.path)) --> string
    """,
    "package.preload" => ~S"""
    package.preload.greet = function() return {hi = "hello"} end
    print(require("greet").hi) --> hello
    """,
    "package.searchers" => ~S"""
    print(#package.searchers, type(package.searchers[1])) --> 2 function
    """,
    "pairs" => ~S"""
    local stock = {apple = 3, pear = 5}
    local total = 0
    for name, count in pairs(stock) do total = total + count end
    print(total) --> 8
    """,
    "pcall" => ~S"""
    print(pcall(function(a, b) return a // b end, 7, 2)) --> true 3
    local ok, e = pcall(error, "boom", 0)
    print(ok, e) --> false boom
    """,
    "print" => ~S"""
    print("total", 3, true, nil) --> total 3 true nil
    """,
    "rawequal" => ~S"""
    local a = {}
    print(rawequal(a, a), rawequal(a, {})) --> true false
    """,
    "rawget" => ~S"""
    local t = setmetatable({}, {__index = function() return "default" end})
    print(t.color, rawget(t, "color")) --> default nil
    """,
    "rawlen" => ~S"""
    print(rawlen({1, 2, 3}), rawlen("four")) --> 3 4
    """,
    "rawset" => ~S"""
    local t = setmetatable({}, {__newindex = function() error("read only") end})
    rawset(t, "color", "red")
    print(t.color) --> red
    """,
    "require" => ~S"""
    -- require("utils") loads utils.lua from where the host says modules are.
    package.loaded.utils = {double = function(n) return n * 2 end}
    print(require("utils").double(4)) --> 8
    """,
    "select" => ~S"""
    print(select("#", "a", "b", "c")) --> 3
    print(select(2, "a", "b", "c")) --> b c
    """,
    "setmetatable" => ~S"""
    local defaults = {color = "blue"}
    local car = setmetatable({}, {__index = defaults})
    print(car.color) --> blue
    """,
    "string.byte" => ~S"""
    print(string.byte("ABC")) --> 65
    print(string.byte("ABC", 1, 3)) --> 65 66 67
    """,
    "string.char" => ~S"""
    print(string.char(76, 117, 97)) --> Lua
    """,
    "string.find" => ~S"""
    print(string.find("hello world", "wor")) --> 7 9
    print(("key=42"):find("(%d+)")) --> 5 6 42
    """,
    "string.format" => ~S"""
    print(string.format("%s has %d items at %.2f", "cart", 3, 9.5)) --> cart has 3 items at 9.50
    print(string.format("%05d %#x", 42, 255)) --> 00042 0xff
    """,
    "string.gmatch" => ~S"""
    for word in string.gmatch("one two", "%a+") do print(word) end
    --> one
    --> two
    """,
    "string.gsub" => ~S"""
    print(string.gsub("hello world", "o", "0")) --> hell0 w0rld 2
    print((("$name!"):gsub("%$(%w+)", {name = "Ada"}))) --> Ada!
    """,
    "string.len" => ~S"""
    print(string.len("hello"), #"hello") --> 5 5
    """,
    "string.lower" => ~S"""
    print(string.lower("Hello")) --> hello
    """,
    "string.match" => ~S"""
    print(string.match("color=red", "(%w+)=(%w+)")) --> color red
    print(string.match("no digits", "%d+")) --> nil
    """,
    "string.pack" => ~S"""
    local bytes = string.pack("<i2", 513)
    print(bytes:byte(1, -1)) --> 1 2
    """,
    "string.packsize" => ~S"""
    print(string.packsize("i4i4")) --> 8
    """,
    "string.rep" => ~S"""
    print(string.rep("ab", 3, ",")) --> ab,ab,ab
    """,
    "string.reverse" => ~S"""
    print(string.reverse("stressed")) --> desserts
    """,
    "string.sub" => ~S"""
    print(string.sub("hello world", 1, 5)) --> hello
    print(("hello world"):sub(-5)) --> world
    """,
    "string.unpack" => ~S"""
    print(string.unpack("<i2", "\1\2")) --> 513 3
    """,
    "string.upper" => ~S"""
    print(string.upper("hello")) --> HELLO
    """,
    "table.concat" => ~S"""
    print(table.concat({"a", "b", "c"}, ", ")) --> a, b, c
    """,
    "table.insert" => ~S"""
    local t = {"a", "c"}
    table.insert(t, "d")
    table.insert(t, 2, "b")
    print(table.concat(t)) --> abcd
    """,
    "table.move" => ~S"""
    local t = table.move({1, 2, 3}, 1, 3, 2)
    print(table.concat(t, " ")) --> 1 1 2 3
    """,
    "table.pack" => ~S"""
    local t = table.pack("a", nil, "c")
    print(t.n, t[3]) --> 3 c
    """,
    "table.remove" => ~S"""
    local t = {"a", "b", "c"}
    print(table.remove(t)) --> c
    print(table.remove(t, 1), #t) --> a 1
    """,
    "table.sort" => ~S"""
    local t = {3, 1, 2}
    table.sort(t)
    print(table.concat(t, " ")) --> 1 2 3
    table.sort(t, function(a, b) return a > b end)
    print(table.concat(t, " ")) --> 3 2 1
    """,
    "table.unpack" => ~S"""
    print(table.unpack({1, 2, 3})) --> 1 2 3
    """,
    "tonumber" => ~S"""
    print(tonumber("42"), tonumber("ff", 16), tonumber("x")) --> 42 255 nil
    """,
    "tostring" => ~S"""
    print(tostring(12.5) .. "!", tostring(nil)) --> 12.5! nil
    """,
    "type" => ~S"""
    print(type(1), type("a"), type({}), type(nil)) --> number string table nil
    """,
    "unpack" => ~S"""
    print(unpack({1, 2, 3})) --> 1 2 3
    """,
    "utf8.char" => ~S"""
    print(utf8.char(72, 105)) --> Hi
    print(#utf8.char(233)) --> 2
    """,
    "utf8.charpattern" => ~S"""
    local n = 0
    for _ in string.gmatch("h\u{e9}!", utf8.charpattern) do n = n + 1 end
    print(n) --> 3
    """,
    "utf8.codepoint" => ~S"""
    print(utf8.codepoint("h\u{e9}!", 1, -1)) --> 104 233 33
    """,
    "utf8.codes" => ~S"""
    for position, code in utf8.codes("\u{e9}!") do print(position, code) end
    --> 1 233
    --> 3 33
    """,
    "utf8.len" => ~S"""
    print(utf8.len("h\u{e9}llo"), #"h\u{e9}llo") --> 5 6
    """,
    "utf8.offset" => ~S"""
    print(utf8.offset("h\u{e9}llo", 3)) --> 4
    """,
    "xpcall" => ~S"""
    local function fail() error({code = 500}) end
    local function explain(e) return "caught " .. e.code end
    print(xpcall(fail, explain)) --> false caught 500
    """
  }

  @doc "The example of a name, or nil."
  @spec get(String.t()) :: String.t() | nil
  def get(name), do: @examples[name]

  @doc "Every name with an example."
  @spec names() :: [String.t()]
  def names, do: Map.keys(@examples)
end
