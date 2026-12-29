# Run with: MIX_ENV=benchmark mix run benchmarks/table_constructor.exs
#
# Table constructors. The short ones run in a loop, where the constructor is
# the hot path; the long ones are evaluated once per iteration.
#
# `limits` repeats each case under an instruction budget and a deadline, on
# builds that have `Lua.set_deadline/2`. `luerl` is the control: it does not
# change with this library.

Code.require_file("helpers.exs", __DIR__)

Application.ensure_all_started(:luerl)
luerl_state = :luerl.init()

loop = fn constructor ->
  "local function f() local n = 0 for i = 1, 200 do local t = #{constructor} n = n + 1 end return n end return f()"
end

long = fn item, count -> "local t = {" <> String.duplicate(item <> ",", count) <> "} return #t" end

sources = %{
  "short: 3 values" => loop.("{i, i, i}"),
  "short: 3 fields" => loop.("{x = i, y = i, z = i}"),
  "short: 60 values" => loop.("{" <> String.duplicate("i,", 60) <> "}"),
  "long: 1000 values" => long.("1", 1000),
  "long: 8000 values" => long.("1", 8000),
  "long: 8000 tables" => long.("{id = 1}", 8000)
}

inputs =
  Map.new(sources, fn {name, source} ->
    {chunk, _lua} = Lua.load_chunk!(Lua.new(), source)
    {:ok, luerl_chunk, luerl_loaded} = :luerl.load(source, luerl_state)
    {name, {chunk, luerl_chunk, luerl_loaded}}
  end)

plain = %{
  "plain" => fn {chunk, _, _} -> Lua.eval!(Lua.new(), chunk) end,
  "luerl" => fn {_, chunk, state} -> {:ok, _, _} = :luerl.do(chunk, state) end
}

jobs =
  if function_exported?(Lua, :set_deadline, 2) do
    Map.put(plain, "limits", fn {chunk, _, _} ->
      [max_instructions: 100_000_000] |> Lua.new() |> Lua.set_deadline(60_000) |> Lua.eval!(chunk)
    end)
  else
    plain
  end

Benchee.run(jobs, Bench.opts(inputs: inputs, time: 2, warmup: 1))
