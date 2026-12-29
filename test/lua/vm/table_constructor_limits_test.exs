defmodule Lua.VM.TableConstructorLimitsTest do
  @moduledoc """
  A table constructor is straight-line code, so it stores its positional values
  in batches: each batch is charged to `:max_instructions` and checks the
  deadline, and the registers it needs do not grow with its length.
  """
  use ExUnit.Case, async: true

  alias Lua.RuntimeException

  # The top-level chunk runs in the interpreter, a function body in the dispatcher.
  @engines [interpreter: {"", ""}, dispatcher: {"local function f() ", " end return f()"}]

  defp list(count, item \\ "1"), do: String.duplicate(item <> ",", count)

  defp script({before, after_}, body), do: before <> body <> after_

  for {engine, wrap} <- @engines do
    describe "#{engine}" do
      @wrap wrap
      @base_budget if engine == :dispatcher, do: 2, else: 1

      test "a deadline that runs out stops a long constructor" do
        # The time is up only once the script is inside the function that holds
        # the constructor, so no earlier check can see it.
        lua =
          Lua.set!(Lua.new(), [:run_out], fn _args, lua ->
            lua = Lua.set_deadline(lua, 1)
            Process.sleep(5)
            {[], lua}
          end)

        for constructor <- ["{#{list(1000)}}", "{#{list(1000, "{id=1}")}}"] do
          code = script(@wrap, "run_out() local t = #{constructor} return 1")

          assert_raise RuntimeException, ~r/deadline exceeded/, fn -> Lua.eval!(lua, code) end
        end
      end

      test "a long constructor is charged to the instruction budget" do
        code = script(@wrap, "local t = {#{list(2000)}} return #t")

        assert_raise RuntimeException, ~r/instruction budget exceeded/, fn ->
          Lua.eval!(Lua.new(max_instructions: 100), code)
        end

        assert {[2000], _lua} = Lua.eval!(Lua.new(max_instructions: 200), code)
      end

      test "a constructor shorter than a batch is not charged" do
        code = script(@wrap, "local n = 0 for i = 1, 20 do local t = {#{list(49)}} n = n + #t end return n")

        assert {[980], _lua} = Lua.eval!(Lua.new(max_instructions: 30), code)
      end

      test "values returned by a trailing call are charged" do
        code = script(@wrap, "local t = {table.unpack({}, 1, 100000)} return 1")

        assert_raise RuntimeException, ~r/instruction budget exceeded/, fn ->
          Lua.eval!(Lua.new(max_instructions: 12_000), code)
        end

        assert {[1], _lua} = Lua.eval!(Lua.new(max_instructions: 12_502), code)
      end

      test "only a group of 50 or more values is charged" do
        # The dispatcher case spends one more instruction, on the call to `f`.
        base = @base_budget

        # 49 values left over after a full group cost nothing; 50 cost 3 more.
        for {count, budget} <- [{49, base}, {50, base + 3}, {99, base + 3}, {100, base + 6}] do
          fixed = script(@wrap, "local t = {#{list(count)}} return #t")
          assert_smallest_budget(fixed, budget, count)

          # The same values, the last of them from a call, which costs one itself.
          call = "local function one() return 1 end local t = {#{list(count - 1)} one()} return #t"
          assert_smallest_budget(script(@wrap, call), budget + 1, count)
        end
      end

      test "values keep their positions across batches" do
        for count <- [0, 1, 49, 50, 51, 99, 100, 101, 175] do
          fixed = Enum.map_join(1..count//1, "", &"#{&1},")

          body = """
          local function three() return 'a', 'b', 'c' end
          local function check(t, extra)
            assert(#t == #{count} + extra, #t)
            for i = 1, #{count} do assert(t[i] == i, i) end
            return t
          end
          local plain = check({#{fixed}}, 0)
          local call = check({#{fixed} three()}, 3)
          assert(call[#{count} + 1] == 'a' and call[#{count} + 3] == 'c')
          local function packed(...) return {#{fixed} ...} end
          assert(check(packed('x', 'y'), 2)[#{count} + 2] == 'y')
          check(packed(), 0)
          local nested = {#{fixed} {#{fixed} three()}, name = {#{fixed}}}
          check(nested[#{count} + 1], 3)
          check(nested.name, 0)
          return true
          """

          assert {[true], _lua} = Lua.eval!(script(@wrap, body))
        end
      end
    end
  end

  test "the registers a constructor needs do not grow with its length" do
    for item <- ["1", "{id = 1}", "#t"] do
      %{prototype: short} = compile("local t = {#{list(50, item)}}")
      %{prototype: long} = compile("local t = {#{list(5000, item)}}")

      assert long.max_registers == short.max_registers
    end

    %{prototype: record} = compile("local t = {#{Enum.map_join(1..5000, ",", &"k#{&1} = #{&1}")}}")
    assert record.max_registers < 10
  end

  defp assert_smallest_budget(code, budget, result) do
    # A budget of 0 is not accepted, so a cost of 1 has nothing below it.
    if budget > 1 do
      assert_raise RuntimeException, ~r/instruction budget exceeded/, fn ->
        Lua.eval!(Lua.new(max_instructions: budget - 1), code)
      end
    end

    assert {[^result], _lua} = Lua.eval!(Lua.new(max_instructions: budget), code)
  end

  defp compile(code) do
    {chunk, _lua} = Lua.load_chunk!(Lua.new(), code)
    chunk
  end
end
