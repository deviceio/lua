defmodule Lua.VM.SpecialFloatTest do
  use ExUnit.Case, async: true

  @prelude "local P, M, N = 1/0, -1/0, 0/0\n"

  # Each chunk runs at the top level and inside a function, which the VM
  # executes on different paths.
  defp eval(code) do
    {top, _} = Lua.eval!(@prelude <> "return " <> code)
    {nested, _} = Lua.eval!(@prelude <> "local function f() return " <> code <> " end return f()")
    assert top === nested, "#{code}: #{inspect(top)} at top level, #{inspect(nested)} in a function"
    top
  end

  defp run(code) do
    {result, _} = Lua.eval!(@prelude <> code)
    result
  end

  describe "arithmetic" do
    for {code, expected} <- [
          {"P, M, N", [:inf, :neg_inf, :nan]},
          {"1/-0.0, -1/-0.0, 0/-0.0", [:neg_inf, :inf, :nan]},
          {"P - P, P + M, M - M, P * 0, 0 * M, P / P", [:nan, :nan, :nan, :nan, :nan, :nan]},
          {"P + 1, 1 + M, 1 - P, P - M, M - 1", [:inf, :neg_inf, :neg_inf, :inf, :neg_inf]},
          {"P * -2, M * M, P * -0.5, P / -2, P / -0.0", [:neg_inf, :inf, :neg_inf, :neg_inf, :neg_inf]},
          {"1 / P, -1 / P, 1 / M, -(0.0) / P", [0.0, -0.0, -0.0, -0.0]},
          {"-P, -M, -N", [:neg_inf, :inf, :nan]},
          {"-(1 - 1), -(0.0), -(-0.0), -(math.mininteger)", [0, -0.0, 0.0, -9_223_372_036_854_775_808]},
          {"N + 1, N * 0, 1 - N, N / N, N // 1, N % 1, N ^ 2", List.duplicate(:nan, 7)},
          {"1e308 * 10, -1e308 * 10, 1e308 + 1e308, -1e308 - 1e308", [:inf, :neg_inf, :inf, :neg_inf]},
          {"1e308 / 0.1, -1e308 / 0.1, 1e308 // 0.1", [:inf, :neg_inf, :inf]},
          {"2.0 ^ 1100, (-2.0) ^ 1101, 0 ^ -1, (-0.0) ^ -1, (-0.0) ^ -2", [:inf, :neg_inf, :inf, :neg_inf, :inf]},
          {"(-8) ^ (1/3), 1 ^ N, N ^ 0, (-1) ^ P", [:nan, 1.0, 1.0, 1.0]},
          {"2 ^ P, 2 ^ M, 0.5 ^ P, P ^ -1, M ^ 3, M ^ -3, M ^ 2", [:inf, 0.0, 0.0, 0.0, :neg_inf, -0.0, :inf]},
          {"1 // 0.0, -1 // 0.0, P // 2, -1 // P, 1.0 // 1", [:inf, :neg_inf, :inf, -0.0, 1.0]},
          {"P % 2, 2 % P, -2 % P, 2 % M, -2 % M, 1.0 % 0", [:nan, 2.0, :inf, :neg_inf, -2.0, :nan]},
          {"'1e999' + 0, '-1e999' * 1, -1e999, 0x1p99999", [:inf, :neg_inf, :neg_inf, :inf]},
          {"P .. '', M .. N", ["inf", "-infnan"]},
          {"type(P), type(M), type(N)", ["number", "number", "number"]}
        ] do
      test code do
        assert eval(unquote(code)) === unquote(Macro.escape(expected))
      end
    end

    test "integer division and modulo by zero still raise" do
      assert_raise Lua.RuntimeException, ~r/divide by zero/, fn -> eval("1 // 0") end
      assert_raise Lua.RuntimeException, ~r/n%0/, fn -> eval("1 % 0") end
    end

    test "bitwise operations on the three raise" do
      for code <- ["P | 0", "M & 1", "N << 1", "~P", "'1e999' | 0"] do
        assert_raise Lua.RuntimeException, ~r/number has no integer representation/, fn -> eval(code) end
      end
    end

    test "constant operands" do
      assert run("local x = P return x + 1, x - 1, x * 2, x * 0") === [:inf, :inf, :inf, :nan]
      assert run("local x = 1e308 return x + 1e308, x * 10, -x - 1e308") === [:inf, :inf, :neg_inf]
    end
  end

  describe "constants" do
    test "an infinite literal as an operand" do
      assert eval("(function(x) return x + 1e999, x - 1e999, x * 1e999, x < 1e999, x > -1e999 end)(1)") ==
               [:inf, :neg_inf, :inf, true, true]

      assert eval("(function(x) return x + 1e999, x == 1e999, x < 1e999 end)(1.5)") == [:inf, false, true]
    end
  end

  describe "comparison" do
    for {code, expected} <- [
          {"N == N, N ~= N, N < 1, N > 1, N <= N, N >= N, 1 < N", [false, true, false, false, false, false, false]},
          {"P == P, M == M, P == M, P > 1.7e308, M < -1.7e308", [true, true, false, true, true]},
          {"P > math.maxinteger, M < math.mininteger, P > P, P >= P, M <= M", [true, true, false, true, true]},
          {"M < P, P < M, P < N, M < N, N < M", [true, false, false, false, false]},
          {"1 < P, 1 > P, 1 > M, 1 <= M", [true, false, true, false]}
        ] do
      test code do
        assert eval(unquote(code)) === unquote(expected)
      end
    end

    test "a string against an infinity is a type error" do
      assert_raise Lua.RuntimeException, ~r/compare number with string/, fn -> eval("P < 'a'") end
    end
  end

  describe "numeric for" do
    defp loop(controls) do
      run("""
      local t = {}
      local function f()
        for i = #{controls} do
          t[#t + 1] = tostring(i)
          if #t >= 3 then break end
        end
      end
      f()
      local top = {}
      for i = #{controls} do
        top[#top + 1] = tostring(i)
        if #top >= 3 then break end
      end
      return table.concat(t, ","), table.concat(top, ",")
      """)
    end

    # The same loops under PUC-Lua 5.4 and 5.5.
    for {controls, expected} <- [
          {"1, P, 1", "1,2,3"},
          {"1, M, 1", ""},
          {"1, N, 1", ""},
          {"1, N, -1", "1,0,-1"},
          {"1, M, -1", "1,0,-1"},
          {"1, P, -1", ""},
          {"1.0, P, 1", "1.0,2.0,3.0"},
          {"1.0, N, 1", "1.0"},
          {"1.0, N, -1", "1.0"},
          {"N, 5, 1", "nan"},
          {"N, 5, -1", "nan"},
          {"1.0, 5, N", ""},
          {"9.0, 5, N", "9.0"},
          {"1, 5, P", "1.0"},
          {"1, 5, M", ""},
          {"5, 1, M", "5.0"},
          {"P, P, 1", "inf,inf,inf"},
          {"M, 0, 1", "-inf,-inf,-inf"},
          {"P, 0, M", "inf"},
          {"1, 5, N", ""},
          {"1e308, P, 1e308", "1.0e308,inf,inf"},
          {"1e308, 1.7e308, 1e308", "1.0e308"}
        ] do
      test controls do
        assert loop(unquote(controls)) == [unquote(expected), unquote(expected)]
      end
    end
  end

  test "concatenation takes the three as numbers, not through the string `__concat`" do
    code = """
    getmetatable("").__concat = function() return "override" end
    return 1.5 .. "x", math.huge .. "x", "x" .. -math.huge, math.huge .. 1
    """

    assert {["1.5x", "infx", "x-inf", "inf1"], _} = Lua.eval!(code)
  end

  describe "math library" do
    for {code, expected} <- [
          {"math.huge, -math.huge, math.huge > 1.7e308", [:inf, :neg_inf, true]},
          {"math.abs(M), math.abs(N), math.floor(P), math.ceil(M), math.floor(N)", [:inf, :nan, :inf, :neg_inf, :nan]},
          {"math.floor(1e300), math.type(P), math.type(N), math.tointeger(P), math.tointeger(N)",
           [1.0e300, "float", "float", nil, nil]},
          {"math.sin(P), math.cos(M), math.tan(N), math.acos(2), math.asin(P)", List.duplicate(:nan, 5)},
          {"math.sqrt(P), math.sqrt(-1), math.sqrt(M)", [:inf, :nan, :nan]},
          {"math.log(0), math.log(-1), math.log(P), math.log(8, 0), math.log(0, 2)",
           [:neg_inf, :nan, :inf, -0.0, :neg_inf]},
          {"math.exp(1000), math.exp(M), math.exp(P), math.deg(1e308), math.rad(M)", [:inf, 0.0, :inf, :inf, :neg_inf]},
          {"math.asin(2), math.sqrt(-math.huge), math.log(8, 1), math.log(8, -2), math.log(1, 1)",
           [:nan, :nan, :inf, :nan, :nan]},
          {"math.atan(P) == math.pi / 2, math.atan(P, P) == math.pi / 4, math.atan(1, M) == math.pi, math.atan(N)",
           [true, true, true, :nan]},
          {"math.atan(-1, M) == -math.pi, tostring(math.atan(-1, P)), tostring(math.atan(1, P))", [true, "-0.0", "0.0"]},
          {"tostring(1 / M), tostring(1 / P), tostring(-1 / M)", ["-0.0", "0.0", "0.0"]},
          {"math.fmod(P, 2), math.fmod(2, P), math.fmod(1, 0.0), math.fmod(N, 1)", [:nan, 2.0, :nan, :nan]},
          {"math.modf(P)", [:inf, 0.0]},
          {"math.max(N, 1), math.max(1, N), math.min(N, 1), math.min(1, N)", [:nan, 1, :nan, 1]},
          {"math.max(1, P, M), math.min(1, P, M), math.max(M, 5), math.min(P, 5)", [:inf, :neg_inf, 5, 5]}
        ] do
      test code do
        assert eval(unquote(code)) === unquote(Macro.escape(expected))
      end
    end

    test "functions that need an integer refuse the three" do
      for code <- ["math.ult(P, 1)", "math.random(1, P)", "math.random(N)", "math.randomseed(P)"] do
        assert_raise Lua.RuntimeException, ~r/number has no integer representation/, fn -> eval(code) end
      end
    end
  end

  describe "string library" do
    for {code, expected} <- [
          {"string.format('%f %.2f %e %G %a %+g % f', P, M, N, P, M, P, P)", ["inf -inf nan INF -inf +inf  inf"]},
          {"string.format('%05.1f|%-6g|%5s', P, M, N)", ["  inf|-inf  |  nan"]},
          {"string.format('%q %q %q', P, M, N)", ["1e9999 -1e9999 (0/0)"]},
          {"string.format('%g', '1e999'), tostring(P), P .. M", ["inf", "inf", "inf-inf"]},
          {"string.gsub('abc', 'b', P)", ["ainfc", 1]},
          {"string.gsub('abc', 'b', function() return M end)", ["a-infc", 1]},
          {"string.rep('x', 2, M)", ["x-infx"]},
          {"string.unpack('d', string.pack('d', P))", [:inf, 9]},
          {"string.unpack('n', string.pack('n', M))", [:neg_inf, 9]},
          {"string.unpack('f', string.pack('f', -1e300))", [:neg_inf, 5]},
          {"(string.unpack('d', string.pack('d', N)))", [:nan]},
          {"string.unpack('z', string.pack('z', P))", ["inf", 5]}
        ] do
      test code do
        assert eval(unquote(code)) === unquote(Macro.escape(expected))
      end
    end

    test "a count or an index of infinity or NaN has no integer representation" do
      for code <- [
            "string.format('%d', 1/0)",
            "string.format('%x', 0/0)",
            "string.format('%c', 1/0)",
            "string.format('%d', '1e999')",
            "string.rep('x', 1/0)",
            "string.rep('x', '1e999')",
            "string.sub('abc', 1/0)",
            "string.byte('abc', 0/0)",
            "string.char(1/0)",
            "string.find('abc', 'b', 1/0)",
            "string.match('abc', 'b', -1/0)",
            "string.gsub('abc', 'b', 'x', 1/0)",
            "string.pack('i4', 1/0)",
            "string.unpack('d', '12345678', 1/0)"
          ] do
        assert_raise Lua.RuntimeException, ~r/number has no integer representation/, fn -> eval(code) end
      end
    end
  end

  describe "tables and keys" do
    test "infinity is a legal key and NaN is refused" do
      assert eval("(function() local t = {} t[P] = 1 t[M] = 2 return t[1/0], t[-1/0], t[N] end)()") == [1, 2, nil]

      for code <- ["t[N] = 1", "rawset(t, N, 1)", "local u = {[N] = 1}"] do
        assert "return pcall(function() local t = {} #{code} end)" |> run() |> List.first() == false
      end

      assert run("local t = {[1/0] = 'a'} local k, v = next(t) return k, v") == [:inf, "a"]
    end

    test "table.sort orders infinities as numbers" do
      assert eval("table.unpack((function() local t = {3, P, 1.5, M, 2} table.sort(t) return t end)())") ==
               [:neg_inf, 1.5, 2, 3, :inf]
    end

    test "table functions" do
      assert eval("table.concat({P, M, 1})") == ["inf-inf1"]

      for code <- [
            "table.insert({}, P, 1)",
            "table.remove({1}, P)",
            "table.concat({}, '', P)",
            "table.unpack({}, 1, P)",
            "table.move({}, 1, P, 2)",
            "select(P, 1)",
            "utf8.char(P)",
            "os.date('%Y', P)",
            "os.difftime(P, 1)",
            "os.difftime(1, N)",
            "error('x', P)",
            "tonumber('10', P)",
            "string.rep('x', N)"
          ] do
        assert "return pcall(function() return #{code} end)" |> run() |> Enum.at(1) =~
                 "number has no integer representation",
               code
      end
    end

    test "tonumber and rawequal" do
      assert eval("tonumber(P), tonumber(M), tonumber('1e999')") == [:inf, :neg_inf, :inf]
      assert eval("rawequal(P, P), rawequal(N, N), rawequal(P, M)") == [true, false, false]
    end
  end

  describe "host boundary" do
    defmodule Host do
      @moduledoc false
      use Lua.API, scope: "host"

      deflua(echo(a, b, c), do: [a, b, c])
    end

    test "eval!, encode! and decode! speak the atoms" do
      assert {[:inf, :neg_inf, :nan], _} = Lua.eval!("return 1/0, -1/0, 0/0")

      for special <- [:inf, :neg_inf, :nan] do
        assert {^special, lua} = Lua.encode!(Lua.new(), special)
        assert Lua.decode!(lua, special) == special
        lua = Lua.set!(lua, [:x], special)
        assert {["float"], _} = Lua.eval!(lua, "return math.type(x)")
      end

      {ref, lua} = Lua.encode!(Lua.new(), %{inf: :neg_inf, neg_inf: [:inf, :nan]})
      lua = Lua.set!(lua, [:t], ref)
      assert {[:neg_inf, :inf], _} = Lua.eval!(lua, "return t[1/0], t[-1/0][1]")
    end

    test "a NaN key cannot be encoded" do
      assert_raise Lua.RuntimeException, ~r/table index is NaN/, fn -> Lua.encode!(Lua.new(), %{nan: 1}) end
    end

    test "a table keyed by infinity decodes to the atom" do
      assert {[[{:inf, :nan}]], _} = Lua.eval!("return {[1/0] = 0/0}")
    end

    test "as_list sorts infinite keys as numbers" do
      pairs = [{:inf, "c"}, {1, "b"}, {:neg_inf, "a"}]
      assert Lua.Table.as_list(pairs, sort: true) == ["a", "b", "c"]
    end

    test "deflua functions receive and return the atoms" do
      lua = Lua.load_api(Lua.new(), Host)

      assert {[:inf, :neg_inf, :nan, "float"], _} =
               Lua.eval!(lua, "local a, b, c = host.echo(1/0, -1/0, 0/0) return a, b, c, math.type(a)")
    end
  end

  describe "host paths and printing" do
    test "set! and get! paths take infinite keys as numbers" do
      lua = Lua.set!(Lua.new(), [:t], %{inf: 42})
      assert Lua.get!(lua, [:t, :inf]) == 42

      lua = Lua.set!(lua, [:t, :neg_inf], 7)
      assert {[42, 7], _} = Lua.eval!(lua, "return t[1/0], t[-1/0]")
    end

    test "a NaN path element raises below the global name" do
      assert_raise Lua.RuntimeException, ~r/table index is NaN/, fn -> Lua.set!(Lua.new(), [:t, :nan], 1) end
      assert Lua.get!(Lua.set!(Lua.new(), [:nan], 1), [:nan]) == 1
    end

    test "reading a path with a NaN key finds nothing, as a Lua read does" do
      lua = Lua.set!(Lua.new(), [:t], %{"nan" => 1})

      assert Lua.get!(lua, [:t, :nan]) == nil
      assert Lua.get!(lua, [:math, :nan]) == nil
      assert {:error, %Lua.RuntimeException{}, _} = Lua.call_function(lua, [:math, :nan], [])
      assert_raise Lua.RuntimeException, ~r/invalid index/, fn -> Lua.get!(lua, [:t, :nan, :x]) end
    end

    test "writing a path with a NaN key raises, a function included" do
      for value <- [1, fn args -> args end] do
        assert_raise Lua.RuntimeException, ~r/table index is NaN/, fn -> Lua.set!(Lua.new(), [:t, :nan], value) end
      end

      assert_raise Lua.RuntimeException, ~r/table index is NaN/, fn -> Lua.sandbox(Lua.new(), [:math, :nan]) end
    end

    test "a failed assert writes the number, not the atom" do
      for {expression, text} <- [{"1/0", "inf"}, {"-1/0", "-inf"}, {"0/0", "nan"}] do
        error = assert_raise Lua.RuntimeException, fn -> Lua.eval!("assert(false, #{expression})") end

        assert Exception.message(error) =~ "assertion failed: #{text} "
        assert Lua.format_exception(error) =~ "assertion failed: #{text}"
        refute Lua.format_exception(error) =~ ":#{text}"
      end
    end

    test "as_string writes expressions that evaluate back to the numbers" do
      source = Lua.Table.as_string([{1, :inf}, {2, :neg_inf}, {3, :nan}])
      assert {[:inf, :neg_inf, :nan], _} = Lua.eval!("local t = #{source} return t[1], t[2], t[3]")

      source = Lua.Table.as_string([{:inf, 1}, {:neg_inf, 2}])
      assert {[1, 2], _} = Lua.eval!("local t = #{source} return t[1/0], t[-1/0]")
    end
  end

  describe "power" do
    test "the exponent is rounded to a float before its parity is read" do
      assert {[:inf, :inf, :inf], _} =
               Lua.eval!("local n = 9007199254740993 return (-math.huge)^n, (-2)^n, (-0.0)^-n")
    end
  end

  describe "garbage collection" do
    test "atoms survive collections" do
      lua = Lua.new(gc: :auto, gc_minor_after: 1)

      assert {[:inf, :neg_inf, :nan, :inf], _} =
               Lua.eval!(lua, """
               local t = {[1/0] = {1/0, -1/0, 0/0}}
               local v = 1/0
               local f = function() return v end
               for i = 1, 200 do local _ = {i} end
               local u = t[1/0]
               return u[1], u[2], u[3], f()
               """)
    end
  end
end
