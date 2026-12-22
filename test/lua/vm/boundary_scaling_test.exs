defmodule Lua.VM.BoundaryScalingTest do
  use ExUnit.Case, async: false

  # Recursion that crosses between the VM and native code at every level must
  # reach its instruction budget in time that grows with the budget, not with
  # its square.
  #
  # Reductions cannot show this: comparing two deep terms is not counted. So the
  # test compares two timings from the same run instead. Eight times the budget
  # should take about eight times as long (a little more, because a deeper heap
  # costs more to collect); quadratic work takes about sixty-four times as long.
  # Each timing is the fastest of several, which discards pauses from a busy
  # machine.
  @shallow 8_000
  @deep 64_000
  @allowed_ratio 24

  for {shape, source} <- [
        {"a table.sort comparator", "local function f() table.sort({1, 2}, function(a, b) f() return a < b end) end f()"},
        {"a string.gsub callback", "local function f() string.gsub('a', 'a', function() f() end) end f()"},
        {"a string.gmatch loop", "local function f() for _ in string.gmatch('a', 'a') do f() end end f()"},
        {"a pcall", "local function f() local ok, e = pcall(function() f() end) if not ok then error(e, 0) end end f()"},
        {"an __index function",
         "local t local function f() local x = t.a end t = setmetatable({}, {__index = function() f() end}) f()"},
        {"a __call metamethod",
         "local t local function f() t() end t = setmetatable({}, {__call = function() f() end}) f()"},
        {"table writes and native calls",
         "local t = {} local function f(n) t[1] = n local x = math.abs(n) local r = f(n + 1) return r end f(1)"}
      ] do
    test "recursion through #{shape} reaches the budget in linear time" do
      shallow = fastest(unquote(source), @shallow)
      deep = fastest(unquote(source), @deep)

      assert deep < shallow * @allowed_ratio,
             "a budget of #{@shallow} took #{shallow}us, a budget of #{@deep} took #{deep}us"
    end
  end

  defp fastest(source, budget) do
    1..3 |> Enum.map(fn _ -> microseconds(source, budget) end) |> Enum.min()
  end

  defp microseconds(source, budget) do
    # A fresh process, so no earlier heap adds to the collection cost.
    fn ->
      lua = Lua.new(max_instructions: budget)
      started = System.monotonic_time(:microsecond)
      assert_raise Lua.RuntimeException, ~r/instruction budget/, fn -> Lua.eval!(lua, source) end
      max(System.monotonic_time(:microsecond) - started, 1)
    end
    |> Task.async()
    |> Task.await(:infinity)
  end
end
