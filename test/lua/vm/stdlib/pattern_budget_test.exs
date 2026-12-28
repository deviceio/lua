defmodule Lua.VM.Stdlib.PatternBudgetTest do
  @moduledoc "Pins pattern-matching limits: instruction budget, captures, depth."
  use ExUnit.Case, async: true

  import Lua.Test.Bounded, only: [eval: 3]

  @lazy_bomb ~S|string.rep("a", 5000), ".-.-.-.-.-.-.-.-b"|
  @greedy_bomb ~S|string.rep("a", 60), "a*a*a*a*a*a*a*a*a*a*a*a*a*a*b"|

  defp budgeted(opts \\ []), do: Lua.new(Keyword.merge([max_instructions: 10_000, max_string_bytes: 1024 * 1024], opts))

  defp eval(lua, code), do: eval(lua, code, timeout_ms: 5_000)

  describe "work done before an error is charged" do
    # Each failing call does the same scan as the call it is compared with.
    @faults [
      {"a malformed pattern, find", ~S|string.find(s, "a*%f")|, ~S|string.find(s, "a*")|},
      {"a malformed pattern, match", ~S|string.match(s, "a*[")|, ~S|string.match(s, "a*")|},
      {"a malformed pattern, gmatch", ~S|string.gmatch(s, "a*%")()|, ~S|string.gmatch(s, "a*")()|},
      {"a malformed pattern, gsub", ~S|string.gsub(s, "a*%b", "x")|, ~S|string.gsub(s, "a*", "x")|},
      {"an invalid capture index", ~S|string.find(s, "a*%2")|, ~S|string.find(s, "a*")|},
      {"an invalid pattern capture", ~S|string.find(s, "a*)")|, ~S|string.find(s, "a*")|},
      {"too many captures", ~S|string.find(s, "a*" .. string.rep("()", 33))|, ~S|string.find(s, "a*")|},
      {"too many captures opened", ~S|string.find(s, "a*" .. string.rep("(", 33))|, ~S|string.find(s, "a*")|},
      {"a pattern too complex", ~S|string.find(deep, "x*" .. string.rep("a?", 250))|, ~S|string.find(deep, "x*a*")|},
      {"an unfinished capture, find", ~S|string.find(s, "a*(")|, ~S|string.find(s, "a*")|},
      {"an unfinished capture, gmatch", ~S|string.gmatch(s, "a*(")()|, ~S|string.gmatch(s, "a*")()|},
      {"an unfinished capture, gsub function", ~S|string.gsub(s, "a+(", function() end)|, ~S|string.gsub(s, "a+", "x")|},
      {"an invalid capture index in a replacement", ~S|string.gsub(s, "a+", "%2")|, ~S|string.gsub(s, "a+", "x")|},
      {"an invalid '%' in a replacement", ~S|string.gsub(s, "a+", "%x")|, ~S|string.gsub(s, "a+", "x")|},
      {"a raising gsub callback", ~S|string.gsub(s, "a+", function() error("boom") end)|, ~S|string.gsub(s, "a+", "x")|},
      {"an invalid replacement value", ~S|string.gsub(s, "a+", function() return {} end)|, ~S|string.gsub(s, "a+", "x")|},
      {"a raising __index", ~S|string.gsub(s, "a+", setmetatable({}, {__index = function() error("boom") end}))|,
       ~S|string.gsub(s, "a+", "x")|}
    ]

    defp scanning do
      [max_instructions: 10_000]
      |> Lua.new()
      |> Lua.set!([:s], String.duplicate("a", 4_000))
      |> Lua.set!([:deep], String.duplicate("x", 4_000) <> String.duplicate("a", 300))
    end

    defp charged(call) do
      {[ok | _], lua} = Lua.eval!(scanning(), "return pcall(function() return #{call} end)")
      {ok, lua.state.instruction_count}
    end

    for {name, failing, succeeding} <- @faults do
      test "#{name} costs about what the same scan without it does" do
        assert {false, failed} = charged(unquote(failing))
        assert {true, succeeded} = charged(unquote(succeeding))
        assert failed >= succeeded * 0.9, "failing: #{failed}, succeeding: #{succeeded}"
      end

      test "a loop over #{name} is stopped by the budget" do
        code = "for _ = 1, 1000 do pcall(function() return #{unquote(failing)} end) end"

        assert {:raised, message} = eval(scanning(), code)
        assert message =~ "instruction budget exceeded"
      end
    end
  end

  describe "a result too large is charged the matching before it" do
    # Each call passes the string ceiling at a different check.
    @oversized [
      {"the unmatched remainder", ~S|string.gsub(s, "b", "x")|},
      {"a literal replacement", ~S|string.gsub(s, "a+", big)|},
      {"an expanded replacement", ~S|string.gsub(s, "a+", "%0")|},
      {"a callback's result", ~S|string.gsub(s, "a+", function() return big end)|},
      {"a match kept by a table", ~S|string.gsub(s, "a+", {})|}
    ]

    for {name, call} <- @oversized do
      test "#{name}" do
        lua =
          [max_instructions: 10_000, max_string_bytes: 100]
          |> Lua.new()
          |> Lua.set!([:s], String.duplicate("a", 4_000))
          |> Lua.set!([:big], String.duplicate("b", 200))

        {[false, message], refused} = Lua.eval!(lua, "return pcall(function() return #{unquote(call)} end)")
        {[true], matched} = Lua.eval!(lua, ~S|return pcall(function() string.find(s, "a+") end)|)

        assert message =~ "resulting string too large"
        assert refused.state.instruction_count >= matched.state.instruction_count * 0.9
      end
    end

    test "a callback that spent the budget reports the budget, not the size" do
      lua = [max_instructions: 1_000, max_string_bytes: 100] |> Lua.new() |> Lua.set!([:big], String.duplicate("b", 200))

      code = ~S"""
      return pcall(string.gsub, "a", "a", function()
        pcall(function() while true do end end)
        return big
      end)
      """

      assert {:ok, [false, message]} = eval(lua, code)
      assert message =~ "instruction budget exceeded"
    end
  end

  describe "a budget already spent" do
    @spent_calls [
      ~S|utf8.offset("abc", 1)|,
      ~S|utf8.offset("abc", 2)|,
      ~S|utf8.offset("abc", 0)|,
      ~S|utf8.offset("abc", -1)|,
      ~S|utf8.offset("abc", 99)|,
      ~S|utf8.offset("", 1)|,
      ~S|utf8.offset("", -1)|,
      ~S|utf8.offset("é", 0, 2)|,
      ~S|string.find("abc", "b+")|,
      ~S|string.match("abc", "")|,
      ~S|string.gmatch("abc", "b")|,
      ~S|g()|,
      ~S|string.gsub("abc", "b", "x")|,
      ~S|string.gsub("abc", "b", "%0")|,
      ~S|string.gsub("abc", "", "")|,
      ~S|string.gsub("abc", "b", 5)|,
      ~S|string.gsub("abc", "b", {})|,
      ~S|string.gsub("abc", "b", function() end)|,
      ~S|string.gsub("abc", "b", "x", 0)|
    ]

    for call <- @spent_calls do
      test "#{call} reports the budget" do
        code = """
        local g = string.gmatch("abc", "b")
        pcall(function() while true do end end)
        return #{unquote(call)}
        """

        assert {:raised, message} = eval(Lua.new(max_instructions: 1_000), code)
        assert message =~ "instruction budget exceeded"
      end
    end
  end

  describe "a replacement expansion the budget cannot pay for" do
    # 200 MB from one match; the heap cap is well under it.
    test "is refused without being built" do
      lua =
        [max_string_bytes: 256 * 1024 * 1024]
        |> budgeted()
        |> Lua.set!([:s], String.duplicate("a", 20_000))
        |> Lua.set!([:repl], String.duplicate("%0", 10_000))

      code = ~S|return pcall(string.gsub, s, "a+", repl)|

      assert {:ok, [false, message]} = eval(lua, code, heap_bytes: 64 * 1024 * 1024, timeout_ms: 5_000)
      assert message =~ "instruction budget exceeded"
    end

    test "is charged once when it can be paid for" do
      lua = Lua.set!(Lua.new(max_instructions: 100_000), [:s], String.duplicate("a", 4_000))

      {[4_000], lua} = Lua.eval!(lua, ~S|return #string.gsub(s, "a+", "%0")|)

      # 4,000 bytes matched and 4,000 written, at 16 to the instruction.
      assert lua.state.instruction_count in 500..520
    end
  end

  describe "instruction budget" do
    test "string.find bombs raise a catchable budget error" do
      for bomb <- [@lazy_bomb, @greedy_bomb] do
        assert {:ok, [false, message]} = eval(budgeted(), "return pcall(string.find, #{bomb})")
        assert message =~ "instruction budget exceeded"
      end
    end

    test "string.match, string.gsub and string.gmatch are metered" do
      for code <- [
            "return pcall(string.match, #{@greedy_bomb})",
            ~s|return pcall(string.gsub, #{@greedy_bomb}, "x")|,
            "return pcall(function() for _ in string.gmatch(#{@greedy_bomb}) do end end)"
          ] do
        assert {:ok, [false, message]} = eval(budgeted(), code)
        assert message =~ "instruction budget exceeded"
      end
    end

    test "aborts an unprotected evaluation" do
      assert {:raised, message} = eval(budgeted(), "return string.find(#{@lazy_bomb})")
      assert message =~ "instruction budget exceeded"
    end

    test "gsub charges every match" do
      code = ~S|return pcall(string.gsub, string.rep("ab", 50000), "%w", "x")|
      assert {:ok, [false, message]} = eval(budgeted(), code)
      assert message =~ "instruction budget exceeded"
    end

    test "gmatch charges each iteration as it runs" do
      full = ~S|return pcall(function() for _ in string.gmatch(string.rep("a", 100000), "a") do end end)|
      assert {:ok, [false, message]} = eval(budgeted(), full)
      assert message =~ "instruction budget exceeded"

      early = ~S|for w in string.gmatch(string.rep("a", 100000), "a") do return w end|
      assert {:ok, ["a"]} = eval(budgeted(), early)
    end

    test "a frontier that matches is charged" do
      # Each start position walks the whole chain of frontiers before "b" fails.
      code = ~S|return pcall(string.find, string.rep("a ", 1000), string.rep("%f[a]", 1000) .. "b")|

      assert {:ok, [false, message]} = eval(Lua.new(max_instructions: 30_000), code)
      assert message =~ "instruction budget exceeded"
      assert {:ok, [true, nil]} = eval(Lua.new(max_instructions: 100_000), code)
    end

    test "charges accumulate across calls" do
      code = ~S"""
      local n = 0
      for i = 1, 5000 do
        if string.find("hello world, hello lua", "l+u") then n = n + 1 end
      end
      return n
      """

      assert {:ok, [20, 21]} = eval(budgeted(), ~S|return string.find("hello world, hello lua", "l+u")|)
      assert {:ok, [false, message]} = eval(budgeted(), "return pcall(function() #{code} end)")
      assert message =~ "instruction budget exceeded"
      assert {:ok, [5000]} = eval(Lua.new(max_instructions: 1_000_000), code)
    end

    test "pcall does not refund the budget" do
      code = """
      local ok, err = pcall(string.find, #{@lazy_bomb})
      local ok2, err2 = pcall(function() for _ = 1, 10 do end end)
      return ok, err, ok2, err2
      """

      assert {:ok, [false, err, false, err2]} = eval(budgeted(), code)
      assert err =~ "instruction budget exceeded"
      assert err2 =~ "instruction budget exceeded"
    end

    test "a gsub callback and the matcher share one tally" do
      gsub = ~S|string.gsub(string.rep("ab", 500), "%w", function(c) for _ = 1, 6 do end return c end)|
      loop = "for _ = 1, 5000 do end"

      assert {:ok, ["ok"]} = eval(budgeted(), "#{gsub} return 'ok'")
      assert {:ok, ["ok"]} = eval(budgeted(), "#{loop} return 'ok'")
      assert {:raised, message} = eval(budgeted(), "#{gsub} #{loop} return 'ok'")
      assert message =~ "instruction budget exceeded"
    end

    test "gsub callback effects survive the budget error" do
      code = ~S"""
      calls = 0
      local ok, err = pcall(string.gsub, string.rep("ab", 50000), "%w", function(c)
        calls = calls + 1
        return c
      end)
      return ok, err, calls
      """

      assert {:ok, [false, err, calls]} = eval(budgeted(), code)
      assert err =~ "instruction budget exceeded"
      assert calls > 0 and calls < 100_000
    end

    test ":infinity does not meter" do
      code = ~S|return string.find(string.rep("a", 25), "a*a*a*a*b")|
      assert {:ok, [false, message]} = eval(Lua.new(max_instructions: 100), "return pcall(function() #{code} end)")
      assert message =~ "instruction budget exceeded"
      assert {:ok, [nil]} = eval(Lua.new(), code)
    end
  end

  describe "realistic workloads" do
    test "log parsing" do
      line = "2024-05-01  12:34:56 [warn] request_id=a1b2c3 latency=42ms status=503 path=/api/v1/items\n"
      log = String.duplicate(line, 1000)

      code = ~s"""
      local log = string.rep(#{inspect(line)}, 1000)
      local total, ids = 0, 0
      for l in log:gmatch("[^\\n]+") do
        local status = l:match("status=(%d+)")
        local s, e = l:find("%[%a+%]")
        if l:match("request_id=(%w+)") then ids = ids + 1 end
        total = total + tonumber(status) + (e - s)
      end
      local squeezed = log:gsub("%s+", " ")
      local filled = ("${a}-${b}"):gsub("%${(%w+)}", {a = "x", b = "y"})
      return total, ids, #squeezed, filled
      """

      squeezed = byte_size(String.replace(log, ~r/\s+/, " "))
      assert {:ok, [508_000, 1000, ^squeezed, "x-y"]} = eval(Lua.new(max_instructions: 1_000_000), code)
    end

    test "a set test is constant time in its item count" do
      code = ~S"""
      local big = "[" .. string.rep("xyz", 100000) .. "a]+"
      local s, e = string.find(string.rep("a", 10000) .. "b", big)
      return s, e,
             string.match("ab_9-Z!", "[%a_%d]+"),
             string.match("ab_9-Z!", "[^%a_]+"),
             string.match("hello-world", "[a-f]+"),
             string.match("]x", "[]]"),
             string.match("a-b", "[a%-]+")
      """

      assert {:ok, [1, 10_000, "ab_9", "9-", "e", "]", "a-"]} = eval(Lua.new(max_instructions: 1_000_000), code)
    end
  end

  describe "structural limits" do
    test "more than 32 captures raises 'too many captures'" do
      for lua <- [Lua.new(), budgeted()] do
        assert {:ok, [false, message]} = eval(lua, ~S|return pcall(string.find, "abc", string.rep("()", 33))|)
        assert message =~ "too many captures"

        assert {:ok, [true, 1, 0 | positions]} = eval(lua, ~S|return pcall(string.find, "abc", string.rep("()", 32))|)
        assert positions == List.duplicate(1, 32)
      end
    end

    test "backtracking past 200 levels raises 'pattern too complex'" do
      deep = ~S|return pcall(string.match, string.rep("a", 200000), string.rep(".?", 200000))|
      shallow = ~S|return pcall(string.match, string.rep("a", 80), string.rep(".?", 80))|

      for lua <- [Lua.new(), Lua.new(max_instructions: 1_000_000)] do
        assert {:ok, [false, message]} = eval(lua, deep)
        assert message =~ "pattern too complex"

        assert {:ok, [true, match]} = eval(lua, shallow)
        assert match == String.duplicate("a", 80)
      end
    end

    test "plain characters spend no depth" do
      code = ~S|return #string.match(string.rep("a", 5000), string.rep("a", 5000))|
      assert {:ok, [5000]} = eval(Lua.new(), code)
    end

    test "a structural error keeps earlier gsub callback effects" do
      # Matches 1-3 are shallow; the 4th trips the depth limit.
      code = ~S"""
      seen = 0
      local subject = "xa xb xc x" .. string.rep("1", 300)
      local ok, err = pcall(string.gsub, subject, "x" .. string.rep("%d?", 300), function()
        seen = seen + 1
      end)
      return ok, err, seen
      """

      assert {:ok, [false, err, 3]} = eval(Lua.new(), code)
      assert err =~ "pattern too complex"
    end
  end

  # The matcher passes over the positions that can't start a match in one walk of
  # the subject. The budget has to see each of them, as if it had been tried.
  describe "positions where a match cannot start" do
    for {code, tally} <- [
          {"return string.find(s, 'a%d')", 63},
          {"return string.find(s, '((%d+))')", 189},
          {"return string.match(s, '[ab]+')", 63},
          {"return string.find(s .. 'a1', 'a%d')", 125},
          {"return #string.gsub(s, '%s+', '')", 126},
          {"local n = 0 for w in string.gmatch(s, '%d') do n = n + 1 end return n", 64}
        ] do
      test "are charged: #{code}" do
        lua = Lua.set!(budgeted(), [:s], String.duplicate("x", 1000))
        {_, lua} = Lua.eval!(lua, unquote(code))
        assert lua.state.instruction_count == unquote(tally)
      end
    end

    # An anchored pattern has one position to try, so nothing after it is read.
    # The call starts at the last of 64 positions, where a search that may move
    # on looks for a stretch to pass over.
    test "are not looked for by an anchored pattern" do
      lua = Lua.set!(budgeted(), [:s], String.duplicate("x", 1000))
      {[nil], lua} = Lua.eval!(lua, "return string.find(s, '^a%d', 64)")
      assert lua.state.instruction_count == 1
    end

    test "do not keep a spent budget walking" do
      lua = [max_instructions: 100] |> Lua.new() |> Lua.set!([:subject], String.duplicate("x", 10_000_000))
      {:reductions, before} = Process.info(self(), :reductions)

      assert_raise Lua.RuntimeException, ~r/instruction/, fn ->
        Lua.eval!(lua, ~S|return string.find(subject, "a%d")|)
      end

      {:reductions, after_call} = Process.info(self(), :reductions)
      assert after_call - before < 1_000_000
    end
  end

  # A search tries 64 positions before it looks for a stretch to pass over, so a
  # match right after that is the easiest to lose.
  describe "matches at multiples of 64" do
    # "a1" at byte offset 64, "a2" at 128, and 255 bytes in all, so the end of
    # the subject is itself the last of 64 positions.
    defp with_matches_at_64_and_128 do
      x = &String.duplicate("x", &1)
      Lua.set!(budgeted(), [:s], x.(64) <> "a1" <> x.(62) <> "a2" <> x.(125))
    end

    for {code, values, tally} <- [
          {"return string.find(s, 'a%d')", [65, 66], 5},
          {"return string.find(s, 'a%d', 66)", [129, 130], 5},
          {"return string.find(s, 'a%d', 100)", [129, 130], 3},
          {"return string.find(s, 'a%d', 63)", [65, 66], 1},
          {"local t = {} for w in string.gmatch(s, 'a%d') do t[#t + 1] = w end return table.concat(t, ' ')", ["a1 a2"],
           20}
        ] do
      test "are found and charged: #{code}" do
        {values, lua} = Lua.eval!(with_matches_at_64_and_128(), unquote(code))
        assert values == unquote(values)
        assert lua.state.instruction_count == unquote(tally)
      end
    end

    # The tally counts matcher steps in sixteens, so one step too many or too
    # few shows only next to a multiple of 16. Each longer replacement adds one
    # step, which puts such a boundary between the first two calls.
    test "are replaced and charged by gsub" do
      tallies =
        for extra <- 0..15 do
          code = """
          local out, n = string.gsub(s, 'a%d', {a1 = string.rep('y', ...), a2 = ''})
          return #out, n
          """

          {values, lua} = Lua.eval!(with_matches_at_64_and_128(), String.replace(code, "...", "#{extra}"))
          assert values == [251 + extra, 2]
          lua.state.instruction_count
        end

      assert tallies == [32 | List.duplicate(33, 15)]
    end
  end
end
