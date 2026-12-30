defmodule Lua.VM.PucBaseLibraryTest do
  @moduledoc """
  Base library behaviour as the Lua 5.3 reference manual (§6.1, §6.4) and
  PUC-Lua's `lbaselib.c` give it.
  """
  use ExUnit.Case, async: true

  defp run(code, lua \\ Lua.new(sandboxed: [])) do
    {results, _lua} = Lua.eval!(lua, code, source: "t.lua")
    results
  end

  describe "assert" do
    test "puts the line of the call before a string message" do
      assert run(~S[
        local ok, message = pcall(function()
          assert(false, "boom")
        end)
        return message
      ]) == ["t.lua:3: boom"]
    end

    test "puts it before the default message" do
      assert run(~S[return select(2, pcall(function() assert(false) end))]) == ["t.lua:1: assertion failed!"]
    end

    test "gives no position when a library function calls it" do
      assert run(~S[return select(2, pcall(assert, false, "boom"))]) == ["boom"]
    end

    test "leaves a value that is not a string alone" do
      assert run(~S[
        local t = {}
        return select(2, pcall(function() assert(false, t) end)) == t
      ]) == [true]
    end

    test "tells the host the message once" do
      error = assert_raise Lua.RuntimeException, fn -> run(~S[assert(false, "boom")]) end
      assert Exception.message(error) =~ "assertion failed: boom"
      refute Exception.message(error) =~ "t.lua:1: boom"
    end
  end

  describe "error levels" do
    test "level 2 is the line that called the function" do
      assert run(~S[
        local function check(x)
          error("bad x", 2)
        end
        local function use()
          check(1)
        end
        return select(2, pcall(function()
          use()
        end))
      ]) == ["t.lua:6: bad x"]
    end

    test "level 3 is one caller further out" do
      assert run(~S[
        local function check() error("deep", 3) end
        local function use()
          check()
        end
        return select(2, pcall(function()
          use()
        end))
      ]) == ["t.lua:7: deep"]
    end

    for {name, script} <- [
          {"pcall", ~S[return select(2, pcall(function() error("m", 2) end))]},
          {"a sort comparator", ~S[
            return select(2, pcall(function()
              table.sort({2, 1}, function() error("m", 2) end)
            end))
          ]},
          {"a gsub replacement", ~S[
            return select(2, pcall(function()
              string.gsub("a", "a", function() error("m", 2) end)
            end))
          ]}
        ] do
      test "a level that reaches #{name} gives no position" do
        assert run(unquote(script)) == ["m"]
      end
    end

    test "a level that reaches a __call metamethod or a for iterator names the line which called it" do
      assert run(~S[
        local check = setmetatable({}, {__call = function() error("m", 2) end})
        return select(2, pcall(function()
          check()
        end))
      ]) == ["t.lua:4: m"]

      assert run(~S[
        return select(2, pcall(function()
          for x in function() error("m", 2) end do end
        end))
      ]) == ["t.lua:3: m"]
    end

    for {name, script} <- [
          {"__add", "return t + 1"},
          {"__eq", "return t == setmetatable({}, getmetatable(t))"},
          {"__lt", "return t < t"},
          {"__concat", "return t .. 'x'"},
          {"__len", "return #t"},
          {"__unm", "return -t"}
        ] do
      test "a level past #{name}, whose caller's line is not known, keeps the line of error" do
        assert run("""
               local function fail() error("m", 2) end
               local t = setmetatable({}, {__index = fail, __newindex = fail, __add = fail, __eq = fail,
                 __lt = fail, __concat = fail, __len = fail, __unm = fail})
               return select(2, pcall(function()
                 #{unquote(script)}
               end))
               """) == ["t.lua:1: m"]
      end
    end

    for {name, script} <- [{"__index", "return t.x"}, {"__newindex", "t.x = 1"}] do
      test "a level past #{name} names the line which indexed" do
        assert run("""
               local function fail() error("m", 2) end
               local t = setmetatable({}, {__index = fail, __newindex = fail})
               return select(2, pcall(function()
                 #{unquote(script)}
               end))
               """) == ["t.lua:4: m"]
      end
    end

    test "a level past the script's callers gives no position" do
      assert run(~S[return select(2, pcall(function() error("m", 9) end))]) == ["m"]
    end

    test "a protected call leaves the levels around it as they were" do
      assert run(~S[
        local function check()
          pcall(function() error("inner", 2) end)
          error("outer", 2)
        end
        return select(2, pcall(function()
          check()
        end))
      ]) == ["t.lua:7: outer"]
    end
  end

  describe "xpcall" do
    test "gives the handler the value of an error raised by a library's caller unchanged" do
      assert run(~S[return xpcall(error, function(m) return m end, "boom")]) == [false, "boom"]
    end

    test "keeps the handler's first result" do
      assert run(~S[return xpcall(error, function() return 1, 2 end, "x")]) == [false, 1]
      assert run(~S[return select("#", xpcall(error, function() end, "x"))]) == [2]
    end

    test "reports an error raised by the handler" do
      assert run(~S[return xpcall(error, function() error("again") end, "x")]) ==
               [false, "error in error handling"]
    end

    test "refuses a handler which cannot be called, before running the function" do
      for {handler, type} <- [{"nil", "nil"}, {"1", "number"}, {"{}", "table"}, {"'f'", "string"}] do
        assert [false, message, false] =
                 run("""
                 local ran = false
                 local ok, message = pcall(xpcall, function() ran = true end, #{handler})
                 return ok, message, ran
                 """)

        assert message =~ "bad argument #2 to 'xpcall' (function expected, got #{type})"
      end
    end

    test "takes a table with a __call metamethod as the handler" do
      assert run(~S[return xpcall(error, setmetatable({}, {__call = function(_, m) return m end}), "boom")]) ==
               [false, "boom"]
    end

    test "takes a string as the handler when strings are callable" do
      assert run(~S[
               getmetatable("").__call = function(self, m) return self .. ":" .. m end
               return xpcall(error, "h", "boom")
             ]) == [false, "h:boom"]
    end
  end

  describe "tostring" do
    test "names a table by __name" do
      assert [name] = run(~S[return tostring(setmetatable({}, {__name = "Point"}))])
      assert name =~ ~r/\APoint: 0x[0-9A-Fa-f]+\z/
    end

    test "takes a number from __tostring as a string" do
      assert run(~S[return tostring(setmetatable({}, {__tostring = function() return 5 end}))]) == ["5"]
    end

    test "refuses any other value from __tostring" do
      script = ~S[
        local t = setmetatable({}, {__tostring = function() return true end})
        return select(2, pcall(function() return tostring(t) end))
      ]

      assert run(script) == ["t.lua:3: '__tostring' must return a string"]
    end
  end

  describe "pairs" do
    test "asks __pairs for the iteration" do
      assert run(~S"""
               local t = setmetatable({}, {__pairs = function(self)
                 return function(_, k) if k == nil then return 1, "one" end end, self, nil, "dropped"
               end})
               local out = {}
               for k, v in pairs(t) do out[#out + 1] = k .. v end
               return table.concat(out), select("#", pairs(t))
             """) == ["1one", 3]
    end
  end

  describe "ipairs" do
    test "names a value which cannot be indexed" do
      for {value, type} <- [{"nil", "nil"}, {"1", "number"}, {"true", "boolean"}, {"print", "function"}] do
        assert [false, message] = run("return pcall(ipairs, #{value})")
        assert message =~ "bad argument #1 to 'ipairs' (table expected, got #{type})"
      end
    end

    test "reads through the metatable of a value that is not a table" do
      assert run(~S[
        local n = 0
        for _ in ipairs("abc") do n = n + 1 end
        return n
      ]) == [0]
    end

    test "still needs a value" do
      assert [false, message] = run(~S[return pcall(ipairs)])
      assert message =~ "value expected"
    end
  end

  describe "load" do
    for {name, args, message} <- [
          {"a given name", ~S["return +", "name"], ~s([string "name"]:1: )},
          {"an = name", ~S["return +", "=name"], "name:1: "},
          {"an @ name", ~S["return +", "@name.lua"], "name.lua:1: "},
          {"no name", ~S["return +"], ~s([string "return +"]:1: )},
          {"a source of two lines", ~S["x = 1\nreturn +"], ~s([string "x = 1..."]:2: )}
        ] do
      test "names the chunk in a syntax error, given #{name}" do
        assert [nil, message] = run("return load(#{unquote(args)})")
        assert String.starts_with?(message, unquote(message)), message
        refute message =~ "\n"
      end
    end

    for {source, message} <- [
          {"if x then", "t:1: 'end' expected near <eof>"},
          {"while x end", "t:1: 'do' expected near 'end'"},
          {"if x end", "t:1: 'then' expected near 'end'"},
          {"for i = 1 do end", "t:1: ',' expected near 'do'"},
          {"local t = {} t[1 = 2", "t:1: ']' expected near '='"},
          {"goto x", "t: no visible label 'x' for goto at line 1"},
          {"do goto l end local a ::l:: return a", "t: goto 'l' at line 1 jumps into the scope of local 'a'"}
        ] do
      test "words the error in #{inspect(source)} as a script writes it" do
        assert run("return load(#{inspect(unquote(source))}, '=t')") == [nil, unquote(message)]
      end
    end

    test "uses the chunk name in errors at run time" do
      assert run(~S[return select(2, pcall(load("error('x')", "=mine")))]) == ["mine:1: x"]
    end

    test "shortens a long name as PUC-Lua does" do
      long = String.duplicate("a", 100)

      assert [nil, message] = run("return load('return +', '#{long}')")
      assert String.starts_with?(message, ~s([string "#{String.duplicate("a", 45)}..."]:1: ))

      assert [nil, message] = run("return load('return +', '@#{long}')")
      assert String.starts_with?(message, "..." <> String.duplicate("a", 56) <> ":1: ")
    end

    test "keeps messages readable when the name is not text" do
      assert [nil, message] = run(~S[return load("return +", "=\255")])
      assert String.valid?(message)
    end

    test "loads text only in a mode that has t" do
      assert run(~S[return load("return 1", "c", "b")]) == [nil, "attempt to load a text chunk (mode is 'b')"]
      assert run(~S[return load("return 1", "c", "bt")()]) == [1]
      assert run(~S[return load("return 1", "c", "t")()]) == [1]
    end

    test "takes a nil environment as given" do
      assert [false, message] = run(~S[return pcall(load("return x", "=c", "t", nil))])
      assert message =~ "attempt to index a nil value"
    end

    test "returns what a reader raises" do
      assert run(~S[return load(function() error("no more", 0) end)]) == [nil, "no more"]
      assert run(~S[
        local t = {}
        local f, e = load(function() error(t) end)
        return f, e == t
      ]) == [nil, true]
    end
  end

  describe "the library's limits" do
    test "a long __name is held to the string limit and charged" do
      code = ~S[return tostring(setmetatable({}, {__name = string.rep("n", 90)}))]

      assert_raise Lua.RuntimeException, ~r/string length overflow|too large/, fn ->
        run(code, Lua.new(max_string_bytes: 100))
      end

      lua = Lua.new(max_instructions: 100_000)
      {[_], lua} = Lua.eval!(lua, ~S[mt = {__name = string.rep("n", 64000)} return mt.__name])

      assert_raise Lua.RuntimeException, ~r/instruction budget exceeded/, fn ->
        Lua.eval!(lua, ~S[for _ = 1, 20000 do tostring(setmetatable({}, mt)) end])
      end
    end

    test "a long load mode is charged" do
      lua = Lua.new(sandboxed: [], max_instructions: 100_000)

      assert_raise Lua.RuntimeException, ~r/instruction budget exceeded/, fn ->
        run(
          ~S[
          local mode = string.rep("b", 64000)
          for _ = 1, 20000 do load("", nil, mode) end
        ],
          lua
        )
      end
    end

    test "a host function which raises inside an xpcall handler is an error in error handling" do
      lua = Lua.set!(Lua.new(), [:host], fn _ -> raise "boom" end)

      assert run(~S[return xpcall(error, host, "first")], lua) == [false, "error in error handling"]
    end

    test "a mode which refuses text stops a reader after its first piece" do
      assert run(~S[
        local calls = 0
        local f, message = load(function()
          calls = calls + 1
          if calls == 1 then return "return 1" end
          error("called again")
        end, nil, "b")
        return f, message, calls
      ]) == [nil, "attempt to load a text chunk (mode is 'b')", 1]
    end
  end

  describe "package.loaded" do
    test "holds the global table" do
      assert run(~S[return package.loaded._G == _G, require("_G") == _G]) == [true, true]
    end
  end

  describe "error levels around library functions" do
    test "level 2 names the line that called the library function which called error" do
      assert run("""
             local function f()
               local _, message = pcall(error, "m", 2)
               return message
             end
             return f()
             """) == ["t.lua:2: m"]
    end

    test "a callback of a library function which pcall called has no position" do
      assert run("""
             local function f()
               local _, a = pcall(table.sort, {2, 1}, function() error("m", 2) end)
               local _, b = pcall(string.gsub, "x", "x", function() error("m", 2) end)
               return a, b
             end
             local function g() return f() end
             return g()
             """) == ["m", "m"]
    end
  end
end
