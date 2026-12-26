defmodule Lua.VM.GCInEvalTest do
  @moduledoc """
  `gc: :auto` also collects while a script runs, in both engines. A loop may only
  free what was made after it was entered, and keeps everything its running and
  waiting frames hold.
  """
  use ExUnit.Case, async: true

  alias Lua.VM.State

  # Collects at every allocation, with a major collection now and then.
  @eager [gc: :auto, gc_minor_after: 1, gc_major_pause: 100]

  # Enough allocations to collect several times.
  @churn "for i = 1, 12 do local t = {{}} local f = function() return t end end"
  @j "local function J() #{@churn} end "

  @programs [
    {"a waiting frame's registers", @j <> "local a = {v = 5} J() return a.v"},
    {"a waiting frame's upvalues",
     @j <> "local g do local cap = {v = 5} g = function() g = nil J() return cap.v end end local r = g() return r"},
    {"a waiting frame's varargs",
     @j <> "local function g(...) J() return (select(1, ...)).v end local r = g({v = 5}) return r"},
    {"a waiting frame's open variables",
     @j <>
       "local function g() local a = {v = 5} local get = function() return a end a = {v = 5} J() return get().v end local r = g() return r"},
    {"an open variable whose closure is gone",
     @j <>
       "local function g() local a = {v = 1} local s = function(x) a = x end s({v = 5}) s = nil J() return a.v end local r = g() return r"},
    {"the running frame's open variable",
     "local a = {v = 1} local s = function(x) a = x end s({v = 5}) s = nil #{@churn} return a.v"},
    {"the running frame's upvalues",
     "local g do local cap = {v = 5} g = function() g = nil #{@churn} return cap.v end end local r = g() return r"},
    {"a generic for's state", "local r = 0 for k, v in pairs({{v = 2}, {v = 3}}) do #{@churn} r = r + v.v end return r"},
    {"an iterator that allocates",
     "local i = 0 local function it() i = i + 1 if i < 3 then return {v = i == 1 and 2 or 3} end end local r = 0 for x in it do #{@churn} r = r + x.v end return r"},
    {"the results of pcall", "local ok, t = pcall(function() return {v = 5} end) #{@churn} return t.v"}
  ]

  for engine <- [:compiled, :interpreted], {name, source} <- @programs do
    test "#{engine}: keeps #{name}" do
      assert {[5], _lua} = Lua.eval!(Lua.new(@eager), chunk(unquote(source), unquote(engine)))
    end
  end

  for engine <- [:compiled, :interpreted] do
    test "#{engine}: garbage made by a loop is freed while it runs" do
      source = "for i = 1, 20000 do local t = {i} local f = function() return t end end"
      {[], lua} = Lua.eval!(Lua.new(gc: :auto), chunk(source, unquote(engine)))
      {[], plain} = Lua.eval!(Lua.new(), chunk(source, unquote(engine)))

      assert map_size(plain.state.tables) - map_size(lua.state.tables) > 15_000
      assert map_size(plain.state.upvalue_cells) - map_size(lua.state.upvalue_cells) > 15_000
    end

    test "#{engine}: a loop frees what the functions it calls made" do
      for source <- [
            "local function f(i) local t = {i} end for i = 1, 20000 do f(i) end",
            "function f(i) return {i} end for i = 1, 20000 do local t = f(i) end",
            "local function f() for j = 1, 100 do local t = {j} end end for i = 1, 200 do f() end"
          ],
          chunk <- [chunk(source, unquote(engine)), interpreted_functions(chunk(source, unquote(engine)))] do
        {[], lua} = Lua.eval!(Lua.new(gc: :auto), chunk)

        assert map_size(lua.state.tables) < 5_000, source
      end
    end

    test "#{engine}: collections grow rarer as a table being filled grows" do
      for source <- [
            "local a = {} for i = 1, 100000 do a[i] = {} end",
            "local a = {} for i = 1, 100000 do a['k' .. i] = {} end"
          ] do
        assert collections(chunk(source, unquote(engine))) < 40, source
      end
    end

    test "#{engine}: values a callback got from earlier calls stay valid" do
      lua =
        Lua.set!(Lua.new(@eager), [:cb], fn _, lua ->
          {[make, churn], lua} =
            Lua.eval!(lua, chunk("return function() return {v = 5} end, function() #{@churn} end", unquote(engine)),
              decode: false
            )

          {:ok, [value], lua} = Lua.call_function(lua, make, [])
          {:ok, _, lua} = Lua.call_function(lua, churn, [])
          {[value], lua}
        end)

      assert {[5], _lua} = Lua.eval!(lua, chunk("local t = cb() #{@churn} return t.v", unquote(engine)))
    end
  end

  test "nothing is collected during an evaluation by default" do
    {[], lua} = Lua.eval!(Lua.new(), "for i = 1, 100 do local t = {} end")

    assert lua.state.gc_at == %State{}.gc_at
    assert map_size(lua.state.tables) > 100
  end

  # A map with more than 32 keys changes its representation, and every state
  # update and read becomes slower. Reductions do not show it.
  test "the state stays a small map" do
    assert map_size(%State{}) <= 32
  end

  # How many collections running `chunk` made. Handlers run in the process that
  # emits, and other tests collect at the same time.
  defp collections(chunk) do
    handler = make_ref()

    :telemetry.attach(handler, [:lua, :gc, :stop], &__MODULE__.count_collection/4, self())

    try do
      Lua.eval!(Lua.new(gc: :auto), chunk)
    after
      :telemetry.detach(handler)
    end

    {:messages, messages} = Process.info(self(), :messages)
    Enum.count(messages, &(&1 == :collected))
  end

  def count_collection(_event, _measurements, _metadata, test) do
    if self() == test, do: send(test, :collected)
  end

  defp chunk(source, :compiled) do
    {:ok, chunk} = Lua.parse_chunk(source)
    chunk
  end

  defp chunk(source, :interpreted) do
    chunk = chunk(source, :compiled)
    %{chunk | prototype: without_bytecode(chunk.prototype)}
  end

  # The main chunk as given, and every function it defines interpreted, so that
  # calls go from one engine to the other.
  defp interpreted_functions(chunk) do
    %{chunk | prototype: %{chunk.prototype | prototypes: Enum.map(chunk.prototype.prototypes, &without_bytecode/1)}}
  end

  defp without_bytecode(prototype) do
    %{prototype | bytecode: nil, prototypes: Enum.map(prototype.prototypes, &without_bytecode/1)}
  end
end
