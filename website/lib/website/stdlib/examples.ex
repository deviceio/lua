defmodule Website.Stdlib.Examples do
  @moduledoc """
  Small scripts behind the "Try it" links of the standard library reference.

  They decide nothing about what the page lists: an entry without one is shown
  without a link. An example the library documents itself is used first. The
  tests run every script here in the Playground's state.
  """

  @examples %{
    "_ENV" => "x = 10\nprint(_ENV.x)",
    "_G" => "x = 10\nprint(_G.x)",
    "_VERSION" => "print(_VERSION)",
    "assert" => "print(pcall(assert, 1 + 1 == 3, \"arithmetic\"))",
    "collectgarbage" => "print(collectgarbage(\"count\"))",
    "debug.traceback" => "print(debug.traceback(\"here\"))",
    "error" => "print(pcall(error, \"something went wrong\"))",
    "getmetatable" => "print(getmetatable(\"text\").__index == string)",
    "ipairs" => "for i, v in ipairs({\"a\", \"b\", \"c\"}) do\n  print(i, v)\nend",
    "math.abs" => "print(math.abs(-7))",
    "math.acos" => "print(math.acos(-1))",
    "math.asin" => "print(math.asin(1))",
    "math.atan" => "print(math.atan(1, 1))",
    "math.ceil" => "print(math.ceil(3.2))",
    "math.cos" => "print(math.cos(math.pi))",
    "math.deg" => "print(math.deg(math.pi))",
    "math.exp" => "print(math.exp(1))",
    "math.floor" => "print(math.floor(3.8))",
    "math.fmod" => "print(math.fmod(7, 3))",
    "math.huge" => "print(math.huge, -math.huge)",
    "math.log" => "print(math.log(8, 2))",
    "math.max" => "print(math.max(3, 9, 4))",
    "math.maxinteger" => "print(math.maxinteger)",
    "math.min" => "print(math.min(3, 9, 4))",
    "math.mininteger" => "print(math.mininteger)",
    "math.modf" => "print(math.modf(3.75))",
    "math.pi" => "print(math.pi)",
    "math.rad" => "print(math.rad(180))",
    "math.random" => "math.randomseed(42)\nprint(math.random(1, 6))",
    "math.sin" => "print(math.sin(math.pi / 2))",
    "math.sqrt" => "print(math.sqrt(16))",
    "math.tan" => "print(math.tan(0))",
    "math.tointeger" => "print(math.tointeger(8.0))",
    "math.ult" => "print(math.ult(1, -1))",
    "math.type" => "print(math.type(1), math.type(1.0), math.type(\"1\"))",
    "next" => "print(next({\"first\", \"second\"}))",
    "os.clock" => "print(os.clock())",
    "os.date" => "print(os.date(\"%Y-%m-%d\"))",
    "os.difftime" => "print(os.difftime(20, 5))",
    "os.time" => "print(os.time())",
    "pairs" => "for k, v in pairs({name = \"lua\", year = 1993}) do\n  print(k, v)\nend",
    "pcall" => "local ok, message = pcall(error, \"boom\")\nprint(ok, message)",
    "print" => "print(\"hello\", 42, true)",
    "rawequal" => "local t = {}\nprint(rawequal(t, t), rawequal(t, {}))",
    "rawget" =>
      "local t = setmetatable({}, {__index = function() return \"default\" end})\nprint(t.x, rawget(t, \"x\"))",
    "rawlen" => "print(rawlen({1, 2, 3}), rawlen(\"four\"))",
    "rawset" => "local t = {}\nrawset(t, \"x\", 1)\nprint(t.x)",
    "select" =>
      "print(select(\"#\", \"a\", \"b\", \"c\"))\nprint(select(2, \"a\", \"b\", \"c\"))",
    "setmetatable" =>
      "local t = setmetatable({}, {__index = function(_, key) return key .. \"!\" end})\nprint(t.hello)",
    "string.byte" => "print(string.byte(\"ABC\", 1, 3))",
    "string.char" => "print(string.char(76, 117, 97))",
    "string.find" => "print(string.find(\"hello world\", \"wor\"))",
    "string.format" => "print(string.format(\"%s has %d items at %.2f\", \"cart\", 3, 9.5))",
    "string.gmatch" =>
      "for word in string.gmatch(\"one two three\", \"%a+\") do\n  print(word)\nend",
    "string.gsub" => "print(string.gsub(\"hello world\", \"o\", \"0\"))",
    "string.len" => "print(string.len(\"hello\"))",
    "string.lower" => "print(string.lower(\"Hello\"))",
    "string.match" => "print(string.match(\"key=value\", \"(%w+)=(%w+)\"))",
    "string.pack" =>
      "local packed = string.pack(\"i4\", 1234)\nprint(#packed, string.unpack(\"i4\", packed))",
    "string.packsize" => "print(string.packsize(\"i4i4\"))",
    "string.rep" => "print(string.rep(\"ab\", 3, \",\"))",
    "string.reverse" => "print(string.reverse(\"stressed\"))",
    "string.sub" => "print(string.sub(\"hello world\", -5))",
    "string.unpack" => "print(string.unpack(\"z\", \"hello\\0\"))",
    "string.upper" => "print(string.upper(\"hello\"))",
    "table.concat" => "print(table.concat({\"a\", \"b\", \"c\"}, \", \"))",
    "table.insert" => "local t = {1, 3}\ntable.insert(t, 2, 2)\nprint(table.concat(t, \" \"))",
    "table.move" => "print(table.concat(table.move({1, 2, 3}, 1, 3, 2), \" \"))",
    "table.pack" => "local t = table.pack(\"a\", nil, \"c\")\nprint(t.n)",
    "table.remove" => "local t = {1, 2, 3}\nprint(table.remove(t), #t)",
    "table.sort" => "local t = {3, 1, 2}\ntable.sort(t)\nprint(table.concat(t, \" \"))",
    "table.unpack" => "print(table.unpack({1, 2, 3}))",
    "tonumber" => "print(tonumber(\"42\"), tonumber(\"ff\", 16), tonumber(\"x\"))",
    "tostring" => "print(tostring(12.5), tostring(nil))",
    "type" => "print(type(1), type(\"a\"), type({}), type(nil))",
    "unpack" => "print(unpack({1, 2, 3}))",
    "utf8.char" => "print(utf8.char(72, 233, 33))",
    "utf8.charpattern" =>
      "for c in string.gmatch(\"h\\u{e9}!\", utf8.charpattern) do\n  print(c)\nend",
    "utf8.codepoint" => "print(utf8.codepoint(\"h\\u{e9}!\", 1, -1))",
    "utf8.codes" =>
      "for position, code in utf8.codes(\"h\\u{e9}!\") do\n  print(position, code)\nend",
    "utf8.len" => "print(utf8.len(\"h\\u{e9}llo\"), #\"h\\u{e9}llo\")",
    "utf8.offset" => "print(utf8.offset(\"h\\u{e9}llo\", 3))",
    "xpcall" => "print(xpcall(error, function(m) return \"caught: \" .. m end, \"boom\"))"
  }

  @doc "The script for a name, or nil."
  def fetch(name), do: Map.get(@examples, name)

  @doc "Every name with a script."
  def all, do: @examples
end
