defmodule Lua.VM.GCTelemetryTest do
  @moduledoc """
  Pins the `[:lua, :gc]` telemetry events: one span per pass, what each carries,
  and that nothing read from the heap is among it.
  """
  use ExUnit.Case, async: true

  alias Lua.GCEvents
  alias Lua.VM.GC

  @garbage "for i = 1, 50 do local t = {{'private'}} end"

  defp heap(lua), do: map_size(lua.state.tables) + map_size(lua.state.upvalue_cells) + map_size(lua.state.userdata)

  # A state that has had its first, major, collection.
  defp collected(opts \\ []), do: opts |> Lua.new() |> Lua.gc()

  defp run(lua, code) do
    {_, lua} = Lua.eval!(lua, code)
    lua
  end

  test "a pass is a start and a stop, with sizes and timings" do
    lua = run(collected(), "kept = {}  #{@garbage} kept[1] = {}")

    {swept, events} = GCEvents.capture(fn -> Lua.gc(lua, mode: :minor) end)

    assert [{:start, start, start_metadata}, {:stop, stop, stop_metadata}] = events
    assert start_metadata == stop_metadata
    assert %{mode: :minor, requested_mode: :minor, trigger: :explicit, telemetry_span_context: ref} = stop_metadata
    assert is_reference(ref)
    assert map_size(stop_metadata) == 4

    assert %{system_time: system_time, monotonic_time: started, heap_size: heap_size, young: young} = start
    assert map_size(start) == 4
    assert is_integer(system_time)
    assert heap_size == heap(lua)
    assert young == 102

    assert stop.duration == stop.monotonic_time - started
    assert stop.heap_before == heap(lua)
    assert stop.heap_after == heap(swept)
    assert stop.freed == 100
    assert stop.freed_tables == 100
    assert stop.freed_upvalues == 0
    assert stop.freed_userdata == 0
    assert stop.young_before == young
    assert stop.remembered == map_size(lua.state.gc.remembered)
    assert stop.next_major_at == swept.state.gc.major_at
  end

  test "freed objects are counted by kind" do
    lua = collected()
    {_, lua} = Lua.encode!(lua, {:userdata, :dropped})
    lua = run(lua, "local n = 1 local f = function() return n end")

    {_, events} = GCEvents.capture(fn -> Lua.gc(lua, mode: :major) end)

    assert [_, {:stop, %{freed_upvalues: 1, freed_userdata: 1, freed: freed, freed_tables: tables}, _}] = events
    assert freed == tables + 2
  end

  test "a minor followed by a major is two spans" do
    lua = run(collected(gc_minor_after: 1, gc_major_pause: 100), "grown = {} for i = 1, 20 do grown[i] = {} end")

    {_, events} = GCEvents.capture(fn -> Lua.gc(lua) end)

    assert [
             {:start, _, %{mode: :minor, requested_mode: :auto}},
             {:stop, _, %{mode: :minor}},
             {:start, _, %{mode: :major, requested_mode: :auto}},
             {:stop, _, %{mode: :major}}
           ] = events

    refute elem(Enum.at(events, 0), 2).telemetry_span_context == elem(Enum.at(events, 2), 2).telemetry_span_context
  end

  test "the first :auto collection of a state is one major span" do
    {_, events} = GCEvents.capture(fn -> Lua.gc(Lua.new()) end)

    assert [{:start, _, %{mode: :major, requested_mode: :auto}}, {:stop, _, _}] = events
  end

  test "nothing is emitted when :auto finds nothing to do" do
    lua = run(collected(), "x = 1")

    assert {^lua, []} = GCEvents.capture(fn -> Lua.gc(lua) end)
  end

  test "an automatic collection says so" do
    lua = Lua.new(gc: :auto, gc_minor_after: 1, gc_major_pause: 100)

    {_, events} = GCEvents.capture(fn -> run(lua, "x = {}") end)

    assert [{:start, _, _}, {:stop, _, _} | _] = events
    assert Enum.all?(events, fn {_, _, metadata} -> metadata.trigger == :automatic end)
  end

  test "nothing read from the heap is in an event" do
    {_, events} =
      GCEvents.capture(fn -> [gc: :auto, gc_minor_after: 1] |> Lua.new() |> run("secret = 'private' #{@garbage}") end)

    assert events != []

    for {_, measurements, metadata} <- events do
      assert Enum.all?(Map.values(measurements), &is_integer/1)
      assert metadata |> Map.delete(:telemetry_span_context) |> Map.values() |> Enum.all?(&is_atom/1)
    end
  end

  test "a pass that raises emits an exception event with the heap taken out" do
    lua = run(collected(), "x = 'private'")

    # A remembered table that is not there: not reachable through the public API.
    state = %{lua.state | gc: %{lua.state.gc | remembered: %{-1 => true}}}

    {_, events} =
      GCEvents.capture(fn ->
        assert_raise KeyError, fn -> GC.collect(state, [], :minor) end
      end)

    assert [{:start, _, start_metadata}, {:exception, measurements, metadata}] = events
    assert %{duration: duration, monotonic_time: _} = measurements
    assert duration >= 0
    assert %{kind: :error, reason: KeyError, stacktrace: stacktrace} = metadata
    assert metadata.telemetry_span_context == start_metadata.telemetry_span_context
    assert Enum.all?(stacktrace, fn {_, _, arity, _} -> is_integer(arity) end)
    refute inspect(metadata, limit: :infinity) =~ "private"
  end
end
