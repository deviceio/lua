# Run with: MIX_ENV=benchmark mix run benchmarks/string_append.exs
#
# Benchmarks building a string one `..` at a time, `s = s .. "0123456789"`,
# which is the loop most sensitive to what `..` does besides copying bytes.
#
# Each size runs:
#
#   - top level: the loop is in the chunk itself
#   - function: the loop is inside a Lua function
#
# with and without `:max_instructions`. The budget is far larger than the
# loop needs, so the rows with it measure the cost of counting, not of
# stopping. Luerl runs the same two chunks as a control. It has no budget.

Code.require_file("helpers.exs", __DIR__)

Application.ensure_all_started(:luerl)

top = fn n ->
  """
  local s = ""
  for i = 1, #{n} do s = s .. "0123456789" end
  return #s
  """
end

in_function = fn n ->
  """
  local function build(n)
    local s = ""
    for i = 1, n do s = s .. "0123456789" end
    return #s
  end
  return build(#{n})
  """
end

unlimited = Lua.new()
limited = Lua.new(max_instructions: 1_000_000_000_000)
luerl = :luerl.init()

load = fn lua, code ->
  {chunk, lua} = Lua.load_chunk!(lua, code)
  fn -> Lua.eval!(lua, chunk) end
end

inputs =
  for n <- [100, 1_000, 10_000] do
    jobs = %{
      "top, no budget" => load.(unlimited, top.(n)),
      "top, budget" => load.(limited, top.(n)),
      "function, no budget" => load.(unlimited, in_function.(n)),
      "function, budget" => load.(limited, in_function.(n)),
      "top, luerl" => fn -> :luerl.do(top.(n), luerl) end,
      "function, luerl" => fn -> :luerl.do(in_function.(n), luerl) end
    }

    {"#{n} appends", jobs}
  end

for {name, jobs} <- inputs do
  Bench.banner("String appends, #{name}")
  Benchee.run(jobs, Bench.opts())
end
