# Run with: MIX_ENV=benchmark mix run benchmarks/pattern_edges.exs
#
# Inputs where work done to make the common case faster buys nothing, and one
# (a match far along a long string) where it pays:
#
#   - a pattern whose first byte or class matches at every position, so there
#     is no position to pass over;
#   - many different patterns, each used once, so there is nothing to reuse;
#   - integer results that do not fit a small machine integer. They sit in a
#     function, where compiled bytecode runs.
#
# `patterns.exs` has the everyday pattern workloads.

Code.require_file("helpers.exs", __DIR__)

setup = """
s = ("a"):rep(5000)
mixed = ("xa"):rep(2500)
words = ("x "):rep(2500)
far = ("x"):rep(5000) .. "a1"
short = {}
for i = 1, 600 do short[i] = "k" .. i end
"""

workloads = [
  {"find: first byte matches everywhere", "return s:find('ab%d')"},
  {"find: first byte matches every other position", "return mixed:find('ab%d')"},
  {"find: a run that is empty at every position", "return s:find('%s*%d')"},
  {"find: the match is at the end of a long string", "return far:find('a%d')"},
  {"gsub: class matches every byte", "return #s:gsub('%a', 'b')"},
  {"gmatch: one-byte words", "local n = 0 for x in words:gmatch('%a') do n = n + 1 end return n"},
  {"gmatch: one-letter words, %a+", "local n = 0 for x in words:gmatch('%a+') do n = n + 1 end return n"},
  {"match: one pattern, short strings",
   "local n = 0 for i = 1, 200 do if short[i]:match('^k(%d+)$') then n = n + 1 end end return n"},
  {"find: 200 different patterns, once each", "for i = 1, 200 do short[i]:find('%d' .. i) end"},
  {"find: 600 different patterns, once each", "for i = 1, 600 do short[i]:find('%d' .. i) end"},
  {"integers: 64-bit hash",
   "local function f() local h = 0xcbf29ce484222325 for i = 1, 2000 do h = (h ~ i) * 0x100000001b3 end return h end return f()"},
  {"integers: 64-bit add chain",
   "local function f() local h = 1 << 61 for i = 1, 2000 do h = h + i; h = h - 1 end return h end return f()"}
]

{_, lua} = Lua.eval!(Lua.new(), setup)

jobs =
  Map.new(workloads, fn {name, source} ->
    {chunk, lua} = Lua.load_chunk!(lua, source)
    {name, fn -> Lua.eval!(lua, chunk) end}
  end)

Bench.banner("speedup edge cases")

Benchee.run(jobs, Bench.opts())
