defmodule Lua.VM.StringChargeTest do
  @moduledoc """
  Pins that the instruction budget bounds the bytes a script can spend
  building strings.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  @budget_error "instruction budget exceeded"

  defp run(code, budget) do
    [max_instructions: budget] |> Lua.new() |> Lua.eval!(code)
  end

  # The instructions `code` spends, found as the smallest budget it runs under.
  defp cost(code, low \\ 1, high \\ 1_000_000)
  defp cost(_code, low, low), do: low - 1

  defp cost(code, low, high) do
    middle = div(low + high, 2)

    try do
      run(code, middle)
      cost(code, low, middle)
    rescue
      Lua.RuntimeException -> cost(code, middle + 1, high)
    end
  end

  describe "a small budget" do
    test "stops many long strings being built" do
      assert_raise Lua.RuntimeException, ~r/#{@budget_error}/, fn ->
        run(
          """
          local s = string.rep('x', 1000000)
          local t = {}
          for i = 1, 1000 do t[i] = s .. i end
          return #t
          """,
          100_000
        )
      end
    end

    test "stops a doubling loop" do
      assert_raise Lua.RuntimeException, ~r/#{@budget_error}/, fn ->
        run("local s = 'x' for i = 1, 30 do s = s .. s end return #s", 100_000)
      end
    end

    test "cannot be spent past with pcall" do
      code = """
      local s = string.rep('x', 100000)
      local t = {}
      for i = 1, 1000 do pcall(function() t[#t + 1] = s .. i end) end
      return #t
      """

      assert_raise Lua.RuntimeException, ~r/#{@budget_error}/, fn -> run(code, 100_000) end
    end

    test "counts long error messages a script keeps catching" do
      code = """
      local o = {}
      local function f() o.#{String.duplicate("k", 10_000)}() end
      local t = {}
      for i = 1, 1000 do local _, e = pcall(f) t[i] = e end
      return #t
      """

      assert_raise Lua.RuntimeException, ~r/#{@budget_error}/, fn -> run(code, 100_000) end
    end
  end

  # Each entry builds a string of at least `16 * n` bytes from `s`, `16 * n`
  # bytes of source text already in the state.
  @producers %{
    "concat" => "return #(s .. 'y')",
    "concat of a number" => "return #(s .. 1)",
    "constant concat" => "return #('y' .. s)",
    "concat in a function" => "local function f(a) return a .. a end return #f(s)",
    "string.rep" => "return #string.rep(s, 1)",
    "string.format" => "return #string.format('%s', s)",
    "string.gsub" => "return #(string.gsub(s, 'x', 'y'))",
    "string.upper" => "return #string.upper(s)",
    "string.lower" => "return #string.lower(s)",
    "string.reverse" => "return #string.reverse(s)",
    "table.concat" => "return #table.concat({s, s})",
    "error position" => "local function f() error(s) end local _, e = pcall(f) f = function() end f() return #e"
  }

  property "building a string costs at least one instruction per 16 bytes" do
    check all(
            n <- integer(64..2048),
            {_name, code} <- member_of(Map.to_list(@producers)),
            max_runs: 100
          ) do
      lua = Lua.set!(Lua.new(max_instructions: n - 1), ["s"], String.duplicate("x", 16 * n))

      assert_raise Lua.RuntimeException, ~r/#{@budget_error}/, fn -> Lua.eval!(lua, code) end
    end
  end

  describe "output longer than the input" do
    test "string.format padding is charged" do
      assert cost(
               "return #string.format('" <> String.duplicate("%99s", 100) <> "'" <> String.duplicate(", 1", 100) <> ")"
             ) >=
               div(9900, 16)
    end

    test "utf8.char is charged for its bytes" do
      code = "local t = {} for i = 1, 100 do t[i] = 0x10FFFF end return #utf8.char(table.unpack(t))"
      without = "local t = {} for i = 1, 100 do t[i] = 65 end return #utf8.char(table.unpack(t))"

      assert cost(code) > cost(without)
    end

    test "os.date is charged for its expansion" do
      long = "return #os.date('" <> String.duplicate("%c", 200) <> "')"
      short = "return #os.date('" <> String.duplicate("xx", 200) <> "')"

      assert cost(long) > cost(short)
    end
  end

  describe "a `..` result under 64 bytes" do
    test "costs nothing more than the instructions that build it" do
      assert cost("local a = 'abc' local b = a .. a return b") ==
               cost("local a = 'abc' local b = a == a return b")
    end

    test "in a loop" do
      assert cost("local s for i = 1, 100 do s = 'item ' .. i end return s") ==
               cost("local s for i = 1, 100 do s = 'item ' == i end return s")
    end
  end

  test "nothing is counted without a budget" do
    lua = Lua.new()
    {_, lua} = Lua.eval!(lua, "local s = string.rep('x', 100000) local t = s .. s return #t")

    assert lua.state.instruction_count == 0
  end

  describe "large `..` results around pcall and `__concat`" do
    # Every `..` here is charged `div(size, 16)` before its result exists, so a
    # call with budget `B` can never report `16 * B` bytes or more. A charge
    # that an error or a metamethod forgot would let the loop build more.
    @budget 100_000

    @body """
    local s = string.rep('x', 1000)
    local m = setmetatable({}, {__concat = function() return 'm' end})

    local function raises()
      local q = s .. s
      record(#q)
      error('x')
    end

    local function meets_metamethod()
      local q = s .. s
      record(#q)
      local x = q .. m
      local y = m .. q
      local z = q .. 1
      record(#z)
    end

    for i = 1, 1000000 do
      local r = s .. s
      record(#r)
      local n = s .. i
      record(#n - #n % 16)
      WRAPPED
    end
    """

    for {engine, template} <- [interpreter: "BODY", dispatcher: "local function main() BODY end main()"],
        {shape, wrapped} <- [
          plain: "",
          pcall: "pcall(raises)",
          metamethod: "meets_metamethod()",
          both: "pcall(raises) pcall(meets_metamethod) meets_metamethod()"
        ] do
      test "stays within the bound in the #{engine}, #{shape}" do
        code = String.replace(unquote(template), "BODY", String.replace(@body, "WRAPPED", unquote(wrapped)))

        lua =
          Lua.set!(Lua.new(max_instructions: @budget), [:record], fn [bytes] ->
            send(self(), {:built, bytes})
            []
          end)

        assert_raise Lua.RuntimeException, ~r/#{@budget_error}/, fn -> Lua.eval!(lua, code) end

        built = built(0)
        assert built < 16 * @budget
        assert built > 8 * @budget
      end
    end

    defp built(total) do
      receive do
        {:built, bytes} -> built(total + bytes)
      after
        0 -> total
      end
    end
  end

  describe "a charge is not lost" do
    test "when a metamethod runs after the concatenation" do
      script = """
      local p = string.rep('x', 256)
      local t = setmetatable({}, {__len = function() local b = p .. p return 0 end})
      for i = 1, 1000 do local a = p .. p local n = #t end
      """

      {_, lua} = Lua.eval!(Lua.new(max_instructions: 1_000_000), script)

      assert lua.state.instruction_count >= 2 * 1000 * 32
    end

    # A concatenation that ends a `for` body leaves its charge for the next
    # pass, or the loop's exit, to write down. A loaded chunk under `pcall`
    # shows whether an error right after the loop still counts it. The `or`
    # keeps the chunk on the interpreter.
    test "when an error follows a `for` loop that ends in a concatenation" do
      for body <- ["local a = p .. p", "a = p .. p"] do
        script = """
        local f = load([[
          local p, a = string.rep('x', 256)
          p = p or a
          for i = 1, 1 do #{body} end
          local z = nil + 1
        ]])
        for i = 1, 1000 do pcall(f) end
        """

        {_, lua} = Lua.eval!(Lua.new(max_instructions: 1_000_000, sandboxed: []), script)

        # `string.rep` charges 16 a pass and the concatenation 32.
        assert lua.state.instruction_count >= 1000 * (16 + 32)
      end
    end

    test "when charging a caught error message spends the budget" do
      name = String.duplicate("n", 10_000)

      for call <- ["pcall(f)", "xpcall(f, function(m) return m end)"] do
        script = "local f = function() local t = {} t.#{name}() end local ok, e = #{call} return ok, e"

        assert {[false, message], _} = Lua.eval!(Lua.new(max_instructions: 100), script)
        assert message =~ "instruction budget exceeded"
      end
    end
  end
end
