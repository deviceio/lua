defmodule Lua.VM.BoundaryScalingTest do
  use ExUnit.Case, async: false

  # Recursion that crosses between the VM and native code at every level must
  # reach its instruction budget in time that grows with the budget, not with
  # its square.
  #
  # Reductions cannot show this: comparing two deep terms is not counted. So the
  # test compares time, against plain Lua recursion run to the same budget in the
  # same test. Linear work through a boundary costs a small multiple of that;
  # quadratic work costs hundreds of times as much. Each timing is the fastest of
  # several. The plain recursion is timed over many runs in a row, so that it lasts
  # about as long as the other and a busy machine slows both alike: a single short
  # run often fits between two preemptions, which a long one cannot.
  @budget 64_000
  @allowed_ratio 100
  @plain_runs 20
  @plain_recursion "local function f() local x = f() return x end f()"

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
      plain = fastest(fn -> Enum.sum(for _ <- 1..@plain_runs, do: microseconds(@plain_recursion)) end)
      crossing = fastest(fn -> microseconds(unquote(source)) end)

      assert crossing * @plain_runs < plain * @allowed_ratio,
             "#{@plain_runs} plain recursions took #{plain}us, one of this recursion took #{crossing}us"
    end
  end

  defp fastest(timing) do
    1..3 |> Enum.map(fn _ -> timing.() end) |> Enum.min()
  end

  defp microseconds(source) do
    # A fresh process, so no earlier heap adds to the collection cost.
    fn ->
      lua = Lua.new(max_instructions: @budget)
      started = System.monotonic_time(:microsecond)
      assert_raise Lua.RuntimeException, ~r/instruction budget/, fn -> Lua.eval!(lua, source) end
      max(System.monotonic_time(:microsecond) - started, 1)
    end
    |> Task.async()
    |> Task.await(:infinity)
  end
end
