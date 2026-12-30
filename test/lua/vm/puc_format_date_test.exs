defmodule Lua.VM.PucFormatDateTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureIO

  alias Lua.Sandbox

  defp run(code, lua \\ Lua.new(sandboxed: [])) do
    {values, _lua} = Lua.eval!(lua, code)
    values
  end

  describe "string.format" do
    test "integer conversions take a precision and #" do
      assert run(~S"""
             return string.format("%.3d|%05.3d|%+.3d|%-6.3x|%.0d|%#x|%#X|%#o|%#o|%#x", 5, 5, 5, 255, 0, 255, 255, 8, 0, 0)
             """) == ["005|  005|+005|0ff   ||0xff|0XFF|010|0|0"]
    end

    test "%a takes a precision, rounding half to even, and #" do
      assert run(~S"""
             return string.format("%.2a|%.0a|%#.0a|%.1a|%.1a|%.3A|%.1a", 1.5, 1.0, 1.0, 1.03125, 1.09375, -2.5, 0.0)
             """) == ["0x1.80p+0|0x1p+0|0x1.p+0|0x1.0p+0|0x1.2p+0|-0X1.400P+1|0x0.0p+0"]
    end

    test "%s is what tostring gives" do
      assert run(~S"""
             local named = setmetatable({}, {__tostring = function() return "a point" end})
             return string.format("%s|%10s|%.3s", named, named, named)
             """) == ["a point|   a point|a p"]
    end

    test "%s of a table with no __tostring is what tostring gives" do
      assert run(~S[local t = {} return string.format("%s", t) == tostring(t)]) == [true]
    end

    test "a __tostring which does not give a string is an error" do
      assert [false, message] =
               run(~S[return pcall(string.format, "%s", setmetatable({}, {__tostring = function() return {} end}))])

      assert message =~ "'__tostring' must return a string"
    end

    test "conversions are checked in order, before a later __tostring runs" do
      assert [message, false] =
               run(~S"""
               local ran = false
               local t = setmetatable({}, {__tostring = function() ran = true error("no") end})
               local _, message = pcall(string.format, "%d%s", {}, t)
               return message, ran
               """)

      assert message =~ "bad argument #2"
    end

    test "a __tostring which returns nil or nothing is an error" do
      for body <- ["return nil", ""] do
        code = """
        local t = setmetatable({}, {__tostring = function() #{body} end})
        return pcall(string.format, "%s", t)
        """

        assert [false, message] = run(code)
        assert message =~ "'__tostring' must return a string"
      end
    end

    test "a spec which cannot be read is refused after the conversions before it" do
      code = """
      local calls = 0
      local t = setmetatable({}, {__tostring = function() calls = calls + 1 return "t" end})
      local _, long = pcall(string.format, "%s %100d", t, 1)
      local _, missing = pcall(string.format, "%s %100d", t)
      return calls, long, missing
      """

      assert [2, long, missing] = run(code)
      assert long =~ "width or precision too long"
      assert missing =~ "no value"
    end

    test "a later error keeps what __tostring did" do
      assert run(~S"""
             local calls = 0
             local t = setmetatable({}, {__tostring = function() calls = calls + 1 return "t" end})
             local first = pcall(string.format, "%s%d", t, {})
             local second = pcall(string.format, "%5s%s%d", t, t, "x")
             return first, second, calls
             """) == [false, false, 3]
    end

    test "%c keeps the low byte, as C does" do
      assert run(~S[return string.format("%c%c%c", 65, 256 + 66, -189)]) == ["ABC"]
    end
  end

  describe "os.date" do
    test "expands the whole set of C99 conversions" do
      # 2021-01-03, a Sunday of ISO week 53 of 2020.
      assert run(~S[return os.date("!%C|%D|%e|%F|%g|%G|%h|%I|%n|%r|%R|%T|%u|%U|%V|%w|%W|%z|%Z|%t.", 1609689845)]) ==
               ["20|01/03/21| 3|2021-01-03|20|2020|Jan|04|\n|04:04:05 PM|16:04|16:04:05|7|01|53|0|00|+0000|UTC|\t."]
    end

    test "the E and O modifiers are accepted" do
      assert run(~S[return os.date("!%Ey %Od %Ec", 0)]) == ["70 01 Thu Jan  1 00:00:00 1970"]
    end

    test "anything else is an error which names it" do
      for {format, named} <- [{"%Q", "%Q"}, {"%Ez", "%Ez"}, {"%", "%"}] do
        assert "return select(2, pcall(os.date, '#{format}', 0))" |> run() |> hd() =~
                 "bad argument #1 to 'os.date' (invalid conversion specifier '#{named}')"
      end
    end
  end

  describe "os.time" do
    test "carries fields over and writes them back" do
      assert run(~S"""
             local t = {year = 2020, month = 14, day = 1, hour = 25, min = -1, sec = 70}
             local time = os.time(t)
             return time, t.year, t.month, t.day, t.hour, t.min, t.sec, t.wday, t.yday, t.isdst
             """) == [1_612_227_610, 2021, 2, 2, 1, 0, 10, 3, 33, false]
    end

    test "a field error keeps what __index did" do
      assert run(~S"""
             local calls = 0
             local function failing(value)
               return setmetatable({year = 2000, month = 1}, {__index = function(_, key)
                 if key == "day" then calls = calls + 1 return value end
               end})
             end
             pcall(os.time, failing(nil))
             pcall(os.time, failing(1.5))
             pcall(os.time, failing(2^40))
             return calls
             """) == [3]
    end

    test "reads and writes the fields through metamethods" do
      assert run(~S"""
             local seen = {}
             local t = setmetatable({}, {
               __index = {year = 2000, month = 1, day = 1},
               __newindex = function(_, key, value) seen[key] = value end
             })
             os.time(t)
             return seen.year, seen.yday
             """) == [2000, 1]
    end
  end

  describe "debug.traceback" do
    test "starts with the line which is running" do
      assert run("local x = 1\nreturn debug.traceback('m')") == ["m\nstack traceback:\n\t<eval>:2: in ?"]
    end

    test "a level leaves out the lines below it" do
      code = """
      local function inner(level) return debug.traceback('m', level) end
      return select(2, inner(1):gsub('in %?', '')), select(2, inner(2):gsub('in %?', '')),
        inner(3), inner(100)
      """

      assert run(code) == [2, 1, "m\nstack traceback:", "m\nstack traceback:"]
    end
  end

  describe "debug.getinfo" do
    test "gives a Lua function its lines, upvalues and short source" do
      code = """
      local a, b = 1, 2
      local function f(x, ...)
        return a + b + x
      end
      local i = debug.getinfo(f)
      return i.what, i.source, i.short_src, i.linedefined, i.lastlinedefined, i.nups, i.nparams, i.isvararg
      """

      assert run(code) == ["Lua", "<eval>", "<eval>", 2, 4, 2, 1, true]
    end

    test "shortens a long chunk name" do
      short = fn name ->
        {:ok, ast} = Lua.Parser.parse("return debug.getinfo(1).short_src")
        {:ok, proto} = Lua.Compiler.compile(ast, source: name)
        {:ok, [short], _} = Lua.VM.execute(proto, Lua.VM.Stdlib.install(Lua.VM.State.new()))
        short
      end

      assert short.("=" <> String.duplicate("a", 70)) == String.duplicate("a", 59)
      assert short.("@" <> String.duplicate("d", 70) <> ".lua") == "..." <> String.duplicate("d", 52) <> ".lua"
      assert short.("@" <> String.duplicate("e", 59)) == String.duplicate("e", 59)
    end

    test "tells the main chunk and a library function apart" do
      assert run(~S"""
             local main = debug.getinfo(load("return 1"))
             local c = debug.getinfo(print)
             return main.what, main.linedefined, c.what, c.short_src, c.linedefined, c.func
             """) == ["main", 0, "C", "[C]", -1, nil]
    end
  end

  describe "io.stderr" do
    defp files(opts), do: Lua.new([sandbox: Sandbox.files(%{})] ++ opts)

    @write ~S[io.write("out") io.stderr:write("err") print("printed")]

    test "writes to the host's standard error" do
      assert capture_io(fn ->
               assert capture_io(:stderr, fn -> run(@write, files([])) end) =~ "err"
             end) == "outprinted\n"
    end

    test "goes to :stderr when the host gave one, and the rest does not" do
      me = self()
      lua = files(stderr: &send(me, {:err, &1}))

      assert capture_io(fn -> run(@write, lua) end) == "outprinted\n"
      assert_received {:err, "err"}
      refute_received {:err, _}
    end

    test "is taken by :stdout when that is all the host gave" do
      me = self()
      run(@write, files(stdout: &send(me, {:out, &1})))

      for expected <- ["out", "err", "printed\n"] do
        assert_received {:out, ^expected}
      end
    end

    test "bytes which are not text do not stop it" do
      assert capture_io(:stderr, fn -> run(~S[io.stderr:write("a\255b")], files([])) end) =~ "a"
    end

    test ":stderr must be a function of one argument" do
      assert_raise ArgumentError, ~r/:stderr must be a function of one argument/, fn -> Lua.new(stderr: :stderr) end
    end
  end
end
