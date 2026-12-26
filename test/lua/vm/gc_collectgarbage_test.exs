defmodule Lua.VM.GCCollectgarbageTest do
  @moduledoc """
  Pins `collectgarbage()` under `gc: :auto`: what each option answers and frees,
  what it costs, and that a script cannot stop the collector.
  """
  use ExUnit.Case, async: true

  alias Lua.VM.State

  # Far enough apart that nothing is collected unless the script asks.
  defp auto(opts \\ []), do: Lua.new([gc: :auto, gc_minor_after: 1_000_000] ++ opts)

  defp run(lua, src) do
    {results, lua} = Lua.eval!(lua, src)
    {results, lua.state}
  end

  defp interpreted(lua, src) do
    {:ok, chunk} = Lua.parse_chunk(src)
    strip = fn strip, proto -> %{proto | bytecode: nil, prototypes: Enum.map(proto.prototypes, &strip.(strip, &1))} end
    {results, lua} = Lua.eval!(lua, %{chunk | prototype: strip.(strip, chunk.prototype)})
    {results, lua.state}
  end

  @garbage "for i = 1, 5000 do local t = {i} end"

  for engine <- [:run, :interpreted] do
    test "collect frees what the script dropped, before the next statement (#{engine})" do
      src = """
      local kept = {}
      local start = collectgarbage("count")
      #{@garbage}
      local before = collectgarbage("count")
      local answer = collectgarbage()
      local after = collectgarbage("count")
      return answer, before - start > 1000, after - start < 10, kept
      """

      {[answer, grew?, shrank?, _], _state} =
        case unquote(engine) do
          :run -> run(auto(), src)
          :interpreted -> interpreted(auto(), src)
        end

      assert answer == 0
      assert grew?
      assert shrank?
    end
  end

  test "collect keeps what waiting frames hold" do
    src = """
    local function inner()
      #{@garbage}
      collectgarbage("collect")
      return 1
    end
    local mine = {7}
    local function outer(...)
      local here = {8}
      inner()
      local there = ...
      return here[1] + there[1]
    end
    local sum = outer({9})
    return sum + mine[1]
    """

    assert {[24], _state} = run(auto(), src)
  end

  test "step collects and says the cycle is done" do
    src = """
    #{@garbage}
    local before = collectgarbage("count")
    local done = collectgarbage("step")
    return done, collectgarbage("count") < before / 2
    """

    assert {[true, true], _state} = run(auto(), src)
  end

  test "a script cannot stop the collector or slow it down" do
    lua = Lua.new(gc: :auto, gc_minor_after: 100)

    src = """
    local stop = collectgarbage("stop")
    local running = collectgarbage("isrunning")
    local pause = collectgarbage("setpause", 100000)
    local again = collectgarbage("setpause", 100000)
    #{@garbage}
    return stop, running, pause, again, collectgarbage("restart")
    """

    assert {[0, true, 200, 200, 0], state} = run(lua, src)
    assert map_size(state.tables) < 500
  end

  test "asking is charged by the size of the heap" do
    lua = auto(max_instructions: 1_000_000)
    {_, %State{instruction_count: idle}} = run(lua, "local t = {} for i = 1, 1000 do t[i] = {} end")

    {_, %State{instruction_count: asked}} =
      run(lua, "local t = {} for i = 1, 1000 do t[i] = {} end collectgarbage()")

    assert asked - idle > 1000
  end

  test "asking is charged by the entries of the tables too" do
    cost = fn entries ->
      lua = Lua.set!(auto(max_instructions: 1_000_000), [:big], Enum.to_list(1..entries))
      {_, %State{instruction_count: count}} = run(lua, "collectgarbage()")
      count
    end

    assert cost.(16_000) - cost.(16) >= 999
  end

  test "a script cannot collect without end inside an instruction budget" do
    assert_raise Lua.RuntimeException, ~r/instruction budget exceeded/, fn ->
      run(auto(max_instructions: 100_000), """
      local t = {}
      for i = 1, 100 do t[i] = {} end
      for i = 1, 100000 do collectgarbage() end
      """)
    end
  end

  test "a call from the host is not left waiting" do
    lua = auto()
    {_, lua} = Lua.eval!(lua, "function make() #{@garbage} end")
    lua = lua |> Lua.call_function!([:make], []) |> elem(1)
    before = map_size(lua.state.tables)
    {[0], lua} = Lua.call_function!(lua, [:collectgarbage], ["collect"])
    assert map_size(lua.state.tables) < before - 4000
    assert lua.state.gc.requested == nil
  end

  test "an evaluation that ends by asking collects" do
    {[0], state} = run(auto(), "#{@garbage} return collectgarbage()")
    assert map_size(state.tables) < 500
    assert state.gc.requested == nil
  end

  test "without automatic collection the answers do not change" do
    src = """
    #{@garbage}
    local kb, bytes = collectgarbage("count")
    return kb, bytes, collectgarbage(), collectgarbage("step"), collectgarbage("isrunning")
    """

    assert {[+0.0, 0, 0, 0, true], state} = run(Lua.new(), src)
    assert map_size(state.tables) > 5000
    assert state.gc.requested == nil
  end
end
