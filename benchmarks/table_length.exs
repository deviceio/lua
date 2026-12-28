# Run with: mix run benchmarks/table_length.exs
#
# Benchmarks scripts that change an array and then ask for its length:
#
#   - stack:     push n items with `t[#t + 1]`, then pop them with `t[#t] = nil`
#   - overwrite: write to a slot that already holds a value, then read `#t`
#
# Both are linear when the table keeps its length through the write, and
# quadratic when it has to count the array again from slot 1.
#
# Compares:
#   - This Lua implementation (pre-compiled chunk)
#   - Luerl (Erlang-based Lua 5.3 implementation)

Code.require_file("helpers.exs", __DIR__)

Application.ensure_all_started(:luerl)

definitions = """
function run_stack(n)
  local t = {}
  for i = 1, n do
    t[#t + 1] = i
  end
  local sum = 0
  while #t > 0 do
    sum = sum + t[#t]
    t[#t] = nil
  end
  return sum
end

function run_overwrite(n)
  local t = {}
  for i = 1, n do
    t[i] = i
  end
  local s = 0
  for i = 1, n do
    t[i] = t[i] * 2
    s = s + #t
  end
  return s
end
"""

{_, lua} = Lua.eval!(Lua.new(), definitions)

luerl_state = :luerl.init()
{:ok, _, luerl_state} = :luerl.do(definitions, luerl_state)

for {name, func} <- [{"Stack push/pop", "run_stack"}, {"Overwrite then #t", "run_overwrite"}] do
  Bench.banner(name)

  call = "return #{func}(2000)"
  {chunk, chunk_lua} = Lua.load_chunk!(lua, call)

  Benchee.run(
    %{
      "lua (chunk)" => fn -> Lua.eval!(chunk_lua, chunk) end,
      "luerl" => fn -> :luerl.do(call, luerl_state) end
    },
    Bench.opts()
  )
end
