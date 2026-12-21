defmodule Lua.PcallVMErrorTest do
  @moduledoc """
  An error raised by the VM or the standard library reaches `pcall` as a Lua
  error with its own message, and never refunds instructions already spent.
  """
  use ExUnit.Case, async: true

  @host_error_message "error in host function"
  @overflow "bad argument in arithmetic expression"

  defmodule HostAPI do
    @moduledoc false
    use Lua.API, scope: "host"

    deflua boom() do
      raise ArgumentError, "secret-token"
    end

    deflua call(func), state do
      Lua.call_function!(state, func, [])
    end

    deflua try_call(func), state do
      case Lua.call_function(state, func, []) do
        {:ok, _results, state} -> {[true], state}
        {:error, _error, state} -> {[false], state}
      end
    end

    deflua run(code), state do
      Lua.eval!(state, code)
    end
  end

  defp lua(opts \\ []), do: opts |> Lua.new() |> Lua.load_api(HostAPI)

  defp eval!(code), do: lua() |> Lua.eval!(code) |> elem(0)

  # The top-level chunk and a function body run on different engines.
  defp both_engines(body) do
    [body, "local function f() #{body} end return f()"]
  end

  defp pcall_message(expression) do
    for code <- both_engines("local x = 1e308 return pcall(function() return #{expression} end)") do
      assert [false, message] = eval!(code)
      message
    end
  end

  describe "pcall over an error raised by the VM" do
    for expression <- [
          "1e308 * 10",
          "x * 10",
          "x * x",
          "10 * x",
          "1e308 + 1e308",
          "x + x",
          "-1e308 - 1e308",
          "-x - x",
          "x / 1e-308",
          "x // 1e-308",
          "math.huge + math.huge"
        ] do
      test "#{expression} names the arithmetic" do
        for message <- pcall_message(unquote(expression)) do
          assert message =~ @overflow
        end
      end
    end

    test "a float loop counter that overflows ends the loop" do
      for code <-
            both_engines("local n = 0 for i = 1e308, 1.7e308, 1e308 do n = n + 1 end return n") do
        assert eval!(code) == [1]
      end
    end

    for {setup, expression} <- [
          {"__index = 5", "t.x"},
          {"__index = true", "t[1]"},
          {"__newindex = 5", "rawset(t, 'y', 1) and nil or (function() t.x = 1 end)()"}
        ] do
      test "indexing through #{setup} is a type error" do
        code =
          "local t = setmetatable({}, {#{unquote(setup)}}) return pcall(function() return #{unquote(expression)} end)"

        for code <- both_engines(code) do
          assert [false, message] = eval!(code)
          assert message =~ "attempt to index a"
        end
      end
    end

    test "the host sees the same message as pcall" do
      for code <- both_engines("local x = 1e308 return x * 10") do
        error = assert_raise Lua.RuntimeException, fn -> eval!(code) end
        assert Exception.message(error) =~ @overflow
      end
    end
  end

  describe "pcall over an error raised by the standard library" do
    for {expression, expected} <- [
          {"math.log(-1)", "bad argument #1 to 'math.log'"},
          {"math.log(0)", "bad argument #1 to 'math.log'"},
          {"math.log(8, 1)", "bad argument #2 to 'math.log'"},
          {"math.log(8, -2)", "bad argument #2 to 'math.log'"},
          {"math.sqrt(-1)", "bad argument #1 to 'math.sqrt'"},
          {"math.sqrt(-math.huge)", "bad argument #1 to 'math.sqrt'"},
          {"math.acos(2)", "bad argument #1 to 'math.acos'"},
          {"math.asin(2)", "bad argument #1 to 'math.asin'"},
          {"math.exp(1000)", "bad argument #1 to 'math.exp'"},
          {"math.deg(1e308)", "bad argument #1 to 'math.deg'"},
          {"os.difftime(1e308, -1e308)", "bad argument #1 to 'os.difftime'"},
          {"('x'):find('[')", "malformed pattern (missing ']')"},
          {"string.match('hello world', '[^]?')", "malformed pattern (missing ']')"},
          {"string.gmatch('a', '[')", "malformed pattern (missing ']')"},
          {"string.gsub('a', '[', '')", "malformed pattern (missing ']')"},
          {"string.find('a', '[%')", "malformed pattern"},
          {"string.find('a', '%b')", "malformed pattern (missing arguments to '%b')"},
          {"string.find('a', '%b%')", "malformed pattern (missing arguments to '%b')"},
          {"string.match('abc', ')')", "invalid pattern capture"},
          {"string.find('x')", "bad argument #2 to 'string.find'"},
          {"string.match('x')", "bad argument #2 to 'string.match'"},
          {"string.gmatch('x')", "bad argument #2 to 'string.gmatch'"},
          {"string.gsub('x')", "bad argument #2 to 'string.gsub'"},
          {"string.gsub('x', 'x')", "bad argument #3 to 'string.gsub'"},
          {"string.find('x', {})", "bad argument #2 to 'string.find'"},
          {"string.sub('abc', 1, 1.5)", "bad argument #3 to 'string.sub'"},
          {"string.sub('abc', 1.5)", "bad argument #2 to 'string.sub'"},
          {"string.sub('abc', 1e308)", "bad argument #2 to 'string.sub'"},
          {"string.sub('abc', 1, 1e308)", "bad argument #3 to 'string.sub'"}
        ] do
      test "#{expression} names the problem" do
        for message <- pcall_message(unquote(expression)) do
          assert message =~ unquote(expected)
        end
      end
    end

    test "repeating an empty string any number of times is empty" do
      assert eval!("return string.rep('', math.maxinteger)") == [""]
    end

    test "string.rep rejects a count no integer can hold" do
      assert [false, message] = eval!("return pcall(string.rep, '', 1e308)")
      assert message =~ "number has no integer representation"
    end

    test "math.type and math.tointeger ignore extra arguments" do
      assert eval!("return math.type(1, nil), math.tointeger(8.0, nil)") == ["integer", 8]
    end
  end

  describe "tonumber" do
    test "converts a base written as a string" do
      code = ~s|return tonumber("10", "16"), tonumber("10", "2"), tonumber("10", " 16.0 "), tonumber("10", "0x10")|
      assert eval!(code) == [16, 2, 16, 16]
    end

    test "charges the scan of a long base to the instruction budget" do
      lua = Lua.set!(lua(max_instructions: 100), [:base], String.duplicate(" ", 16_000) <> "16")

      assert_raise Lua.RuntimeException, ~r/instruction budget/, fn ->
        Lua.eval!(lua, ~s|return tonumber("10", base)|)
      end
    end

    test "rejects a base that is not an integer" do
      for {base, expected} <- [{~s|"x"|, "number expected, got string"}, {~s|"2.5"|, "no integer representation"}] do
        assert [false, message] = eval!(~s|return pcall(tonumber, "10", #{base})|)
        assert message =~ expected
      end
    end

    test "reads a doubled sign as not a number" do
      assert eval!(~s|return tonumber("+-9"), tonumber("0x-9"), tonumber("10", 2.0)|) == [nil, nil, 2]
    end
  end

  describe "the instruction budget" do
    @budget 10_000

    for expression <- [
          "1e308 * 10",
          "x * 10",
          "math.log(-1)",
          "('x'):find('[')",
          "string.find('x')",
          "host.boom()"
        ] do
      test "work done before #{expression} stays charged" do
        for trapped <- [
              "pcall(function() for _ = 1, 4000 do end local x = 1e308 local _ = #{unquote(expression)} end)",
              "pcall(function() local function f() for _ = 1, 4000 do end local x = 1e308 local _ = #{unquote(expression)} end f() end)"
            ],
            code <- both_engines("for _ = 1, 10 do #{trapped} end return 'refunded'") do
          assert_raise Lua.RuntimeException, ~r/instruction budget/, fn ->
            Lua.eval!(lua(max_instructions: @budget), code)
          end
        end
      end
    end

    @spin "for _ = 1, 4000 do end"

    for {name, trapped} <- [
          {"call_function! raising a VM error", "pcall(host.call, function() #{@spin} local x = nil return x.y end)"},
          {"call_function! raising a host error", "pcall(host.call, function() #{@spin} host.boom() end)"},
          {"call_function returning a VM error", "host.try_call(function() #{@spin} local x = nil return x.y end)"},
          {"call_function returning a host error", "host.try_call(function() #{@spin} host.boom() end)"},
          {"eval! raising a VM error", "pcall(host.run, '#{@spin} local x = nil return x.y')"},
          {"eval! raising a host error", "pcall(host.run, '#{@spin} host.boom()')"}
        ] do
      test "work done inside #{name} stays charged" do
        for code <- both_engines("for _ = 1, 10 do #{unquote(trapped)} end return 'refunded'") do
          assert_raise Lua.RuntimeException, ~r/instruction budget/, fn ->
            Lua.eval!(lua(max_instructions: @budget), code)
          end
        end
      end
    end

    test "call_function/3 from the host keeps the writes made before a host error" do
      {_, lua} = Lua.eval!(lua(), "n = 0 function f() n = 1 host.boom() end")

      assert {:error, error, lua} = Lua.call_function(lua, :f, [])
      refute Map.has_key?(error.original, :__lua_state__)
      assert Lua.get!(lua, [:n]) == 1
    end

    test "writes made before a trapped error are kept" do
      for expression <- ["1e308 * 10", "math.log(-1)", "host.boom()"],
          code <-
            both_engines("local n = 0 pcall(function() n = 1 local _ = #{expression} end) return n") do
        assert eval!(code) == [1]
      end
    end

    test "a host exception message stays out of pcall" do
      assert eval!("return pcall(host.boom)") == [false, @host_error_message]
    end
  end

  describe "arithmetic at the edge of the float range" do
    @max "1.7976931348623157e308"

    for {expression, expected} <- [
          {"x % 3", 2.0},
          {"x % -3", -1.0},
          {"-x % 3", 1.0},
          {"-x % -3", -2.0},
          {"1e308 % 1e-308", :math.fmod(1.0e308, 1.0e-308)}
        ] do
      test "#{expression} returns the floored remainder" do
        for code <- both_engines("local x = #{@max} return pcall(function() return #{unquote(expression)} end)") do
          assert eval!(code) == [true, unquote(expected)]
        end
      end
    end

    test "a huge float modulo stays inside the instruction budget" do
      code = """
      for _ = 1, 10 do
        pcall(function()
          for _ = 1, 4000 do end
          return #{@max} % 3
        end)
      end
      return 'refunded'
      """

      for code <- both_engines(code) do
        assert_raise Lua.RuntimeException, ~r/instruction budget/, fn ->
          Lua.eval!(lua(max_instructions: 10_000), code)
        end
      end
    end

    test "no operator or numeric for reports a host error at the float limit" do
      expressions = ~w[x+x x-(-x) x*x x/0.5 x//0.5 x%3 x^2 -x '1e400'+1 -'1e400' '1e308'*10 x//-x x%x]
      loops = ["for i = x, x, x do end", "for i = -x, x, x do break end", "for i = 1, x, x do end"]

      statements = Enum.map(expressions, &"local _ = #{&1}") ++ loops

      for statement <- statements, code <- both_engines("local x = #{@max} return pcall(function() #{statement} end)") do
        assert [ok? | rest] = eval!(code)
        assert ok? or hd(rest) != @host_error_message, statement
      end
    end
  end
end
