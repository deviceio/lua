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

  # Gives the running script a deadline and outlives it, so the next clock read finds
  # it past however fast or slow the machine is.
  defp run_out(lua) do
    lua = Lua.set_deadline(lua, 1)
    Process.sleep(5)
    lua
  end

  # `run_out()` in Lua. A deadline set before the script starts can be over before
  # the script reaches its `pcall`, which then traps nothing.
  defp with_run_out(lua) do
    Lua.set!(lua, [:run_out], fn _args, lua -> {[], run_out(lua)} end)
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

  test "a duration far in the future is accepted" do
    lua = Lua.set_deadline(Lua.new(), 60_000)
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
    script = "return pcall(function() run_out() while true do end end)"
    {[false, _message], lua} = Lua.eval!(with_run_out(Lua.new()), script)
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
    started = now()
    lua = Lua.set_deadline(Lua.new(), 50)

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

  test "pcall traps the error, which comes back at the next check" do
    lua = with_run_out(Lua.new())
    script = "return pcall(function() run_out() while true do end end)"
    {[false, message], _lua} = Lua.eval!(lua, script)

    assert message =~ "deadline exceeded"

    assert_deadline(lua, """
    local spin = function() while true do end end
    pcall(function() run_out() spin() end)
    while true do pcall(spin) end
    """)
  end

  test "heap effects before the error are kept" do
    script = "return pcall(function() seen = 1 run_out() while true do end end)"
    {[false, _message], lua} = Lua.eval!(with_run_out(Lua.new()), script)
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

  describe "a function written in Elixir" do
    setup do
      test = self()

      lua =
        Lua.set!(Lua.new(), [:effect], fn _args ->
          send(test, :ran)
          []
        end)

      %{lua: lua}
    end

    for {name, script} <- [
          {"a call", "effect()"},
          {"a call from a compiled function", "local function f() effect() end f()"},
          {"a generic for iterator", "for _ in effect do end"},
          {"a metamethod", "local t = setmetatable({}, {__index = effect}) return t.x"},
          {"pcall", "pcall(effect)"}
        ] do
      test "does not start once the deadline has passed: #{name}", %{lua: lua} do
        assert_deadline(passed(lua), unquote(script))
        refute_received :ran
      end
    end

    test "does not start after a pcall trapped the deadline", %{lua: lua} do
      assert_deadline(with_run_out(lua), "pcall(function() run_out() while true do end end) effect()")
      refute_received :ran
    end
  end

  describe "calls a library function makes" do
    for {name, script} <- [
          {"a string.gsub replacement", ~s[return string.gsub("aaa", "a", slow)]},
          {"a table.sort comparator", "local t = {3, 2, 1} table.sort(t, slow)"}
        ] do
      test "#{name} checks the deadline" do
        test = self()

        for lua <- [Lua.new(), Lua.new(max_instructions: 1_000_000)] do
          lua =
            Lua.set!(lua, [:slow], fn _args, lua ->
              send(test, :ran)
              {[], run_out(lua)}
            end)

          assert_deadline(lua, unquote(script))
          assert_received :ran
          refute_received :ran
        end
      end
    end

    test "Lua.call_function/3 checks it too" do
      {[ref], lua} = Lua.eval!(Lua.new(), "return function() return 1 end", decode: false)

      assert {:error, %RuntimeException{} = error, lua} = Lua.call_function(run_out(lua), ref, [])
      assert Exception.message(error) =~ "deadline exceeded"
      assert Lua.deadline(lua) == 0
    end
  end

  # Under `:max_instructions`, library work advances the same tally the deadline
  # counts on, so it can step over every tick that would read the clock.
  test "library work charged to the instruction budget cannot keep a loop running" do
    for bytes <- [16, 128, 16 * 127, 16 * 255, 16 * 256] do
      lua = [max_instructions: 100_000_000] |> Lua.new() |> Lua.set_deadline(20)

      assert_deadline(lua, """
      local s = string.rep("x", #{bytes})
      while true do local _ = s:upper() end
      """)
    end
  end

  describe "with gc: :auto" do
    # `arm` ends the deadline once `kept` is built, so where the script stops
    # does not depend on how fast the machine is.
    @script """
    function churn()
      kept = {}
      for i = 1, 100 do kept[i] = {i * 10} end
      arm()
      while true do local garbage = {} end
    end
    """

    @check """
    for i = 1, 100 do local garbage = {i} end
    local sum = 0
    for _, v in ipairs(kept) do sum = sum + v[1] end
    return #kept, sum
    """

    defp churning do
      lua =
        [gc: :auto, gc_minor_after: 10]
        |> Lua.new()
        |> Lua.set!([:arm], fn _args, lua -> {[], Lua.set_deadline(lua, 0)} end)

      {[], lua} = Lua.eval!(lua, @script)
      {lua, map_size(lua.state.tables)}
    end

    # `kept` and its 100 entries. A collection while the script runs promotes
    # whatever it finds live, so some of the garbage waits for a major one.
    defp assert_kept_only(lua, baseline) do
      assert map_size(lua.state.tables) in (baseline + 101)..(2 * (baseline + 101))
    end

    defp assert_usable(lua, baseline) do
      assert {[100, 50_500], lua} = lua |> Lua.set_deadline(:infinity) |> Lua.eval!(@check)
      assert_kept_only(lua, baseline)
    end

    test "the state call_function/3 returns when the deadline fires still evaluates and collects" do
      {lua, baseline} = churning()

      assert {:error, %RuntimeException{}, lua} = Lua.call_function(lua, :churn, [])
      assert_kept_only(lua, baseline)
      assert_usable(lua, baseline)
    end

    test "so does the state after a pcall trapped it" do
      {lua, baseline} = churning()

      assert {[false, _message], lua} = Lua.eval!(lua, "return pcall(churn)")
      assert_kept_only(lua, baseline)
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
