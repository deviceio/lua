defmodule Lua.VM.DeadlineTest do
  @moduledoc """
  Pins `Lua.set_deadline/2`: once the deadline passes, running Lua raises a
  catchable `"deadline exceeded"` error on both the interpreter and the
  compiled-dispatcher path, a `pcall` that traps it cannot keep the script
  running, and a host can give a nested call a shorter deadline so only that
  call fails.
  """
  use ExUnit.Case, async: true

  alias Lua.RuntimeException

  defp now, do: System.monotonic_time(:millisecond)
  defp passed(lua), do: Lua.set_deadline(lua, 0)

  # A deadline that is over but not yet found to be, so only a clock read ends the script.
  defp expired(lua) do
    lua = Lua.set_deadline(lua, 1)
    Process.sleep(5)
    lua
  end

  defp assert_deadline(lua, script) do
    assert_raise RuntimeException, ~r/deadline exceeded/, fn -> Lua.eval!(lua, script) end
  end

  test "no deadline by default" do
    assert Lua.deadline(Lua.new()) == :infinity
    assert {[45], _lua} = Lua.eval!(Lua.new(), "local s = 0 for i = 1, 9 do s = s + i end return s")
  end

  test "deadline/1 returns the milliseconds left, counting down" do
    lua = Lua.set_deadline(Lua.new(), 60_000)
    assert Lua.deadline(lua) in 59_000..60_000
    Process.sleep(20)
    assert Lua.deadline(lua) <= 59_980
  end

  test "deadline/1 is 0 once the time is up, never negative" do
    lua = Lua.set_deadline(Lua.new(), 1)
    Process.sleep(5)
    assert Lua.deadline(lua) == 0
    assert Lua.deadline(passed(Lua.new())) == 0
  end

  test ":infinity clears the deadline" do
    lua = Lua.set_deadline(Lua.new(), 10)
    assert Lua.deadline(Lua.set_deadline(lua, :infinity)) == :infinity
  end

  test "to_timeout/1 values are accepted" do
    lua = Lua.set_deadline(Lua.new(), to_timeout(minute: 1))
    assert Lua.deadline(lua) in 59_000..60_000
  end

  test "set_deadline/2 rejects anything but a non-negative integer or :infinity" do
    for bad <- [-1, 1.5, "10", nil, :passed, :soon] do
      assert_raise ArgumentError, ~r/non-negative integer number of milliseconds or :infinity/, fn ->
        Lua.set_deadline(Lua.new(), bad)
      end
    end
  end

  test "a deadline of 0 is passed immediately" do
    assert_raise RuntimeException, ~r/deadline exceeded/, fn ->
      Lua.eval!(Lua.set_deadline(Lua.new(), 0), "while true do end")
    end
  end

  test "a passed deadline stays on the returned state" do
    {[false, _message], lua} = Lua.eval!(passed(Lua.new()), "return pcall(function() while true do end end)")
    assert Lua.deadline(lua) == 0
  end

  test "the executor's and dispatcher's clock strides match the state's" do
    for file <- ["executor.ex", "dispatcher.ex"] do
      source = File.read!(Path.join(File.cwd!(), "lib/lua/vm/" <> file))
      assert source =~ "@deadline_stride #{Lua.VM.State.deadline_stride()}\n"
    end
  end

  test "a passed deadline ends a top-level loop" do
    assert_raise RuntimeException, ~r/deadline exceeded/, fn ->
      Lua.eval!(passed(Lua.new()), "while true do end")
    end
  end

  test "a passed deadline ends a loop in a compiled function" do
    assert_raise RuntimeException, ~r/deadline exceeded/, fn ->
      Lua.eval!(passed(Lua.new()), "local function spin() while true do end end spin()")
    end
  end

  test "a passed deadline ends unbounded recursion" do
    assert_raise RuntimeException, ~r/deadline exceeded/, fn ->
      Lua.eval!(passed(Lua.new()), "local function f() return f() end f()")
    end
  end

  test "the deadline is read from the clock, not fixed when the call starts" do
    lua = Lua.set_deadline(Lua.new(), 50)
    started = now()

    assert_raise RuntimeException, ~r/deadline exceeded/, fn ->
      Lua.eval!(lua, "while true do end")
    end

    assert now() - started >= 50
  end

  test "work that finishes before the deadline is not interrupted" do
    lua = Lua.set_deadline(Lua.new(), 60_000)

    assert {[500_000_500_000], _lua} =
             Lua.eval!(lua, "local s = 0 for i = 1, 1000000 do s = s + i end return s")
  end

  test "pcall traps the error, which comes back on the next ticks" do
    {[false, message], _lua} =
      Lua.eval!(passed(Lua.new()), "return pcall(function() while true do end end)")

    assert message =~ "deadline exceeded"

    assert_raise RuntimeException, ~r/deadline exceeded/, fn ->
      Lua.eval!(passed(Lua.new()), """
      local spin = function() while true do end end
      while true do pcall(spin) end
      """)
    end
  end

  test "heap effects before the error are kept" do
    lua = Lua.set_deadline(Lua.new(), 20)
    {[false, _message], lua} = Lua.eval!(lua, "return pcall(function() seen = 1 while true do end end)")
    assert {[1], _lua} = lua |> Lua.set_deadline(:infinity) |> Lua.eval!("return seen")
  end

  test "the instruction budget still applies with a deadline set" do
    lua = [max_instructions: 1000] |> Lua.new() |> Lua.set_deadline(60_000)

    assert_raise RuntimeException, ~r/instruction budget exceeded/, fn ->
      Lua.eval!(lua, "while true do end")
    end
  end

  test "a host gives a nested call its own deadline, and only that call fails" do
    # The Elixir function stands in for a host that calls back into Lua while an outer
    # call waits on it: the callback runs on the same state with a passed deadline, the
    # error ends it, and the outer call carries on once the old deadline is back.
    lua =
      Lua.set!(Lua.new(), [:host_call], fn [callback], lua ->
        outer = Lua.deadline(lua)
        nested = Lua.set_deadline(lua, 0)

        {result, lua} =
          case Lua.call_function(nested, callback, []) do
            {:ok, _values, lua} -> {"finished", lua}
            {:error, %RuntimeException{} = error, lua} -> {Exception.message(error), lua}
          end

        {[result], Lua.set_deadline(lua, outer)}
      end)

    {[message, total], _lua} =
      Lua.eval!(lua, """
      local message = host_call(function() while true do end end)
      local s = 0
      for i = 1, 100000 do s = s + i end
      return message, s
      """)

    assert message =~ "deadline exceeded"
    assert total == 5_000_050_000
  end

  test "a host restores the outer deadline after a pcall trapped it" do
    lua =
      Lua.set!(Lua.new(), [:host_call], fn [callback], lua ->
        outer = Lua.deadline(lua)
        nested = Lua.set_deadline(lua, :infinity)
        {:ok, _values, nested} = Lua.call_function(nested, callback, [])
        {[outer == 0], Lua.set_deadline(nested, outer)}
      end)

    assert_raise RuntimeException, ~r/deadline exceeded/, fn ->
      Lua.eval!(passed(lua), """
      pcall(function() while true do end end)
      local passed = host_call(function() return 1 end)
      local function f() return passed end
      return f()
      """)
    end
  end

  describe "calls a library function makes" do
    for {name, script} <- [
          {"a string.gsub replacement", ~s[return string.gsub("aaa", "a", function() end)]},
          {"a table.sort comparator", "local t = {3, 2, 1} table.sort(t, function(a, b) return a < b end)"}
        ] do
      test "#{name} checks the deadline" do
        for lua <- [Lua.new(), Lua.new(max_instructions: 1_000_000)] do
          assert_deadline(expired(lua), unquote(script))
        end
      end
    end

    test "Lua.call_function/3 checks it too" do
      {[ref], lua} = Lua.eval!(Lua.new(), "return function() return 1 end", decode: false)

      assert {:error, %RuntimeException{} = error, lua} = Lua.call_function(expired(lua), ref, [])
      assert Exception.message(error) =~ "deadline exceeded"
      assert Lua.deadline(lua) == 0
    end
  end

  # Under `:max_instructions`, library work advances the same tally the deadline
  # counts on, so it can step over every instruction that would read the clock.
  describe "library work charged to the instruction budget" do
    test "reads the clock when it is charged" do
      lua = expired(Lua.new(max_instructions: 1_000_000))

      assert_deadline(lua, ~s[return string.upper(string.rep("x", 64))])
    end

    test "reads the clock after a pattern match" do
      assert_deadline(expired(Lua.new(max_instructions: 1_000_000)), ~s[return string.match("abc", "b+")])
    end

    test "cannot keep a loop running whatever each iteration costs" do
      for bytes <- [16, 128, 16 * 127, 16 * 255, 16 * 256] do
        lua = [max_instructions: 100_000_000] |> Lua.new() |> Lua.set_deadline(20)

        assert_deadline(lua, """
        local s = string.rep("x", #{bytes})
        while true do local _ = s:upper() end
        """)
      end
    end
  end

  describe "with gc: :auto" do
    @script """
    function churn()
      kept = {}
      local i = 0
      while true do
        i = i + 1
        local garbage = {i}
        if i % 10 == 0 and #kept < 100 then kept[#kept + 1] = garbage end
      end
    end
    """

    @check """
    for i = 1, 100 do local garbage = {i} end
    local sum = 0
    for _, v in ipairs(kept) do sum = sum + v[1] end
    return #kept, sum
    """

    defp churning do
      {[], lua} = [gc: :auto, gc_minor_after: 10] |> Lua.new() |> Lua.eval!(@script)
      {Lua.set_deadline(lua, 20), map_size(lua.state.tables)}
    end

    defp assert_usable(lua, baseline) do
      assert {[100, 50_500], lua} = lua |> Lua.set_deadline(:infinity) |> Lua.eval!(@check)
      # `kept` and its 100 entries, and no garbage.
      assert map_size(lua.state.tables) == baseline + 101
    end

    test "the state call_function/3 returns when the deadline fires still evaluates and collects" do
      {lua, baseline} = churning()

      assert {:error, %RuntimeException{}, lua} = Lua.call_function(lua, :churn, [])
      assert map_size(lua.state.tables) == baseline + 101
      assert_usable(lua, baseline)
    end

    test "so does the state after a pcall trapped it" do
      {lua, baseline} = churning()

      assert {[false, _message], lua} = Lua.eval!(lua, "return pcall(churn)")
      assert map_size(lua.state.tables) == baseline + 101
      assert_usable(lua, baseline)
    end

    test "the state held when eval!/2 raises is untouched" do
      {lua, baseline} = churning()

      assert_deadline(lua, "churn()")

      assert {[nil], lua} = lua |> Lua.set_deadline(:infinity) |> Lua.eval!("return kept")
      assert map_size(lua.state.tables) == baseline
    end
  end
end
