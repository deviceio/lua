defmodule Lua.VM.NativeWorkBudgetTest do
  @moduledoc "Pins the instruction budget's charge for work done inside stdlib calls."
  use ExUnit.Case, async: true

  import Lua.Test.Bounded, only: [eval: 2, eval: 3]

  # The inputs come from the host, so the call named is the one the budget meets.
  @single_call_bombs [
    ~S|return select("#", string.byte(s, 1, -1))|,
    ~S|local t = {string.byte(s, 1, -1)} return #t|,
    ~S|return select("#", utf8.codepoint(s, 1, -1))|,
    ~S|for i = 1, 200 do string.find(as, needle, 1, true) end|,
    ~S|return #string.format("%q", newlines)|,
    ~S|return #os.date(dates)|,
    ~S|return #string.pack(padding)|,
    ~S|return #table.concat(t)|,
    ~S|table.sort(t) return #t|,
    ~S|return #string.rep("x", 1000000)|,
    ~S|return #string.upper(s)|,
    ~S|return #string.lower(s)|,
    ~S|return #string.reverse(s)|,
    ~S|return utf8.offset(s, 1000000)|,
    ~S|return string.gsub("x", "x", s)|
  ]

  # A refused call spends a few thousand reductions whatever the input size,
  # while walking these inputs in Elixir spends hundreds of thousands or more.
  # Reductions count work done rather than time taken, so machine load does not
  # move them. They do not see the inside of a native copy or search.
  @refused_reductions 100_000

  defp budgeted, do: Lua.new(max_instructions: 10_000, max_call_depth: 100, max_string_bytes: 1024 * 1024)

  defp budget_error?({:raised, message}), do: message =~ "instruction budget exceeded"
  defp budget_error?({:ok, [false, message]}), do: message =~ "instruction budget exceeded"
  defp budget_error?(_result), do: false

  defp assert_charged(lua, call) do
    result = eval(lua, protected(call))
    assert {:ok, [false, message]} = result, "#{call}\n  => #{inspect(result, limit: 5)}"
    assert message =~ "instruction budget exceeded", call
  end

  defp assert_charged_before_work(lua, call) do
    assert_charged(lua, call)
    assert_refused_cheaply(lua, protected(call))
  end

  defp protected(call), do: "return pcall(function() return #{call} end)"

  # Run only after `eval` has shown that `code` terminates within its caps.
  defp assert_refused_cheaply(lua, code) do
    :erlang.garbage_collect()
    {:reductions, before} = Process.info(self(), :reductions)

    try do
      Lua.eval!(lua, code)
    rescue
      Lua.RuntimeException -> :refused
    end

    {:reductions, after_call} = Process.info(self(), :reductions)
    spent = after_call - before

    assert spent < @refused_reductions, "#{code}\n  => spent #{spent} reductions before the refusal"
  end

  defp loaded do
    budgeted()
    |> Lua.set!([:s], String.duplicate("x", 1_000_000))
    |> Lua.set!([:as], String.duplicate("a", 1_000_000))
    |> Lua.set!([:needle], String.duplicate("a", 500_000) <> "b")
    |> Lua.set!([:newlines], String.duplicate("\n", 900_000))
    |> Lua.set!([:dates], String.duplicate("%Y", 200_000))
    |> Lua.set!([:padding], String.duplicate("x", 1_000_000))
    |> Lua.set!([:digits], String.duplicate("9", 300_000))
    |> Lua.set!([:t], Enum.to_list(1..200_000))
  end

  test "single-call bombs fail fast under a small budget" do
    lua = loaded()

    for code <- @single_call_bombs do
      result = eval(lua, code)
      assert budget_error?(result), "#{code}\n  => #{inspect(result, limit: 5)}"
      assert_refused_cheaply(lua, code)
    end
  end

  describe "a call is charged for its input, before the work" do
    setup do
      %{lua: loaded()}
    end

    test "string and utf8 calls, per byte scanned or built", %{lua: lua} do
      for call <- [
            ~S|string.byte(s, 1, -1)|,
            ~S|utf8.codepoint(s, 1, -1)|,
            ~S|utf8.len(s)|,
            ~S|string.upper(s)|,
            ~S|string.lower(s)|,
            ~S|string.reverse(s)|,
            ~S|string.find(s, "y", 1, true)|,
            ~S|string.format("%q", s)|,
            ~S|string.format("%s", s)|,
            ~S|string.rep("ab", 500000)|,
            ~S|os.date(dates)|,
            ~S|string.pack(padding)|,
            ~S|string.packsize(padding)|,
            ~S|string.unpack(padding, s)|
          ] do
        assert_charged_before_work(lua, call)
      end
    end

    test "utf8.offset and a gsub replacement string, per byte scanned", %{lua: lua} do
      for call <- [
            ~S|utf8.offset(s, 1000000)|,
            ~S|utf8.offset(s, -999999)|,
            ~S|string.gsub("x", "x", s)|
          ] do
        assert_charged_before_work(lua, call)
      end
    end

    test "string to number conversions, per byte scanned", %{lua: lua} do
      for call <- [
            ~S|tonumber(digits)|,
            ~S|tonumber(s, 36)|,
            ~S|math.tointeger(digits)|
          ] do
        assert_charged_before_work(lua, call)
      end
    end

    test "table calls, per element visited or returned", %{lua: lua} do
      for call <- [
            ~S|table.unpack(t)|,
            ~S|table.concat(t, ",")|,
            ~S|table.sort(t)|,
            ~S|table.insert(t, 1, 0)|,
            ~S|table.remove(t, 1)|,
            ~S|table.move(t, 1, #t, 2)|
          ] do
        assert_charged_before_work(lua, call)
      end
    end
  end

  describe "string operands converted to numbers are charged" do
    # `d` parses to 7 and costs about an eighth of the budget to build and
    # again to convert, so a few conversions trip it; uncharged, the loop ends.
    for {name, prefix, body} <- [
          {"arithmetic", "", "s = s + (d + 0)"},
          {"unary minus", "", "s = s + -d"},
          {"a bitwise operator", "", "s = s + (d | 0)"},
          {"a shift with the string on the right", "", "s = s + (1 << d)"},
          {"an arithmetic error caught by pcall", "local e = d .. 'x'", "pcall(function() return e + 0 end)"},
          {"a non-callable metamethod", "local t = setmetatable({}, {__add = 1})", "pcall(function() return d + t end)"},
          {"a non-callable string metamethod", "getmetatable('').__unm = 0", "s = s + -d"},
          {"a numeric for", "", "for j = d, 0 do end"}
        ] do
      test "#{name} at top level" do
        code = ~s"""
        local d = string.rep("0", 20000) .. "7"
        #{unquote(prefix)}
        local s = 0
        for i = 1, 1500 do
          #{unquote(body)}
        end
        """

        assert budget_error?(eval(budgeted(), code, timeout_ms: 5_000))
      end

      test "#{name} in a function" do
        code = ~s"""
        return (function()
          local d = string.rep("0", 20000) .. "7"
          #{unquote(prefix)}
          local s = 0
          for i = 1, 1500 do
            #{unquote(body)}
          end
        end)()
        """

        assert budget_error?(eval(budgeted(), code, timeout_ms: 5_000))
      end
    end
  end

  test "string.pack charges the string arguments it parses" do
    code = ~S"""
    local z = string.rep("0", 20000) .. "7"
    for i = 1, 1500 do
      string.pack("i4i4i4i4", z, z, z, z)
    end
    """

    assert budget_error?(eval(budgeted(), code, timeout_ms: 5_000))

    failing = ~S"""
    local b = string.rep("0", 20000) .. "x"
    for i = 1, 1500 do
      pcall(string.pack, "i4", b)
    end
    """

    assert budget_error?(eval(budgeted(), failing, timeout_ms: 5_000))
  end

  test "string.pack does not charge arguments its format never reads" do
    code = ~S"""
    local unread = string.rep("x", 100000)
    return #string.pack("i4", 1, unread)
    """

    assert {:ok, [4]} = eval(budgeted(), code, timeout_ms: 5_000)
  end

  test "charges accumulate across calls" do
    lua = Lua.set!(budgeted(), [:s], String.duplicate("a", 100_000))

    assert {:ok, [100_000]} = eval(lua, "return #string.upper(s)")
    assert budget_error?(eval(lua, "return pcall(function() string.upper(s) string.upper(s) end)"))
  end

  test "utf8.offset is charged for the bytes it crosses, not the whole string" do
    lua = Lua.set!(budgeted(), [:s], String.duplicate("x", 200_000))

    assert {:ok, [nil, nil]} = eval(lua, "return utf8.offset(s, -1, 1), utf8.offset(s, 3, -1)")
  end

  # One character followed by continuation bytes: the count of characters says
  # nothing about how far the scan goes.
  test "utf8.offset stops scanning where the budget ends" do
    lua = Lua.set!(Lua.new(max_instructions: 100), [:s], "x" <> String.duplicate("\x80", 1_000_000))

    for call <- [~S|utf8.offset(s, 2)|, ~S|utf8.offset(s, 0, #s)|, ~S|utf8.offset(s, -1)|] do
      assert_charged_before_work(lua, call)
    end
  end

  test "utf8.offset near the end of its budget answers right or not at all" do
    lua = Lua.set!(Lua.new(max_instructions: 100), [:s], String.duplicate("é", 2_000))

    for {call, expected} <- Enum.flat_map(770..820, &offset_cases/1) do
      case eval(lua, "return #{call}") do
        {:ok, [position]} -> assert position == expected, call
        result -> assert budget_error?(result), "#{call}\n  => #{inspect(result)}"
      end
    end
  end

  # The n-th character from either end of 2000 two-byte characters.
  defp offset_cases(n), do: [{"utf8.offset(s, #{n})", 2 * n - 1}, {"utf8.offset(s, -#{n})", 4_001 - 2 * n}]

  test "a replacement string is charged for each match it is expanded for" do
    lua = Lua.set!(budgeted(), [:repl], String.duplicate("%1", 50_000))

    assert budget_error?(eval(lua, ~S|return string.gsub("yyyy", "(x-)", repl)|))
  end

  test "table.sort calls a comparator no more often than it charges for" do
    code = ~S"""
    local t, calls = {}, 0
    for i = 1, 1000 do t[i] = i end
    table.sort(t, function(a, b) calls = calls + 1 return false end)
    return calls
    """

    assert {:ok, [calls]} = eval(Lua.new(), code)
    assert calls <= 1000 * ceil(:math.log2(1000))
  end

  test "ordinary calls still run under a small budget" do
    code = ~S"""
    local words = {}
    for w in string.gmatch("the quick brown fox jumps over the lazy dog", "%a+") do
      words[#words + 1] = string.upper(w)
    end
    table.sort(words)
    local n, z = string.unpack("<i4 z", string.pack("<i4 z", 42, "hi"))
    return table.concat(words, ",", 1, 3),
           string.format("%q|%5.2f", "a\nb", 3.14159),
           select("#", string.byte(string.rep("ab", 5000), 1, -1)),
           utf8.len("héllo"), n, z, tonumber("ff", 16), tonumber("  12  ") + 1,
           #string.rep("ab", 3000, "-"), os.date("!%Y", 0)
    """

    assert {:ok, ["BROWN,DOG,FOX", ~s|"a\\\nb"| <> "| 3.14", 10_000, 5, 42, "hi", 255, 13, 8999, "1970"]} =
             eval(budgeted(), code)
  end
end
