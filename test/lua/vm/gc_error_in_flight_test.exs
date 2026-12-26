defmodule Lua.VM.GCErrorInFlightTest do
  @moduledoc """
  An error value on its way from the function that raised it to the script or
  host function that reads it keeps every table and closure it holds, whatever
  is collected on the way.
  """
  use ExUnit.Case, async: true

  # Collects at every allocation, with a major collection now and then.
  @eager [gc: :auto, gc_minor_after: 1, gc_major_pause: 100]

  @setup_script """
  function churn()
    -- What it keeps for a while outlives minor collections, so that major
    -- ones come due.
    local held = {}
    for i = 1, 200 do
      local t = {{i}}
      local f = function() return t end
      held[i] = f
    end

    -- Makes the next allocation run a major collection.
    collectgarbage()
    local t = {}
  end

  local function boom()
    local up = {v = "up"}
    return {
      name = "boom",
      nested = {list = {1, 2, 3}, deep = {v = "deep"}},
      fn = function() return up.v end
    }
  end

  function fail() churn() error(boom()) end

  function read(e)
    local l = e.nested.list
    return table.concat({e.name, l[1], l[2], l[3], e.nested.deep.v, e.fn()}, " ")
  end
  """

  @read "boom 1 2 3 deep up"

  # How the host function `relay` carries the error of `fail` back to Lua.
  # `Lua.call_function!/3` raises a message in place of a table, so a host that
  # passes the value on returns it as the reason.
  @relays [:as_reason, :after_eval, :rescued_nested]

  @catches [
    {"pcall", "local ok, e = pcall(relay) assert(not ok) churn() return read(e)"},
    {"error raised again by a pcall handler",
     """
     local ok, e = pcall(function()
       local ok, e = pcall(relay)
       churn()
       error(e)
     end)
     assert(not ok)
     churn()
     return read(e)
     """},
    {"xpcall with a handler that allocates",
     """
     local ok, e = xpcall(relay, function(e) churn() return e end)
     assert(not ok)
     churn()
     return read(e)
     """},
    {"xpcall with a handler that wraps the value",
     """
     local ok, w = xpcall(relay, function(e) churn() local w = {cause = e} churn() return w end)
     assert(not ok)
     churn()
     return read(w.cause)
     """},
    {"xpcall with a handler that drops the value and then fails",
     """
     local ok, e = xpcall(relay, function(e) e = nil churn() error("handler") end)
     assert(not ok)
     churn()
     return read(e)
     """},
    {"pcall of a pcall, several times over",
     """
     local kept = {}
     for i = 1, 3 do
       local ok, e = pcall(function() local ok, e = pcall(relay) churn() error(e) end)
       churn()
       kept[i] = e
     end
     assert(read(kept[1]) == read(kept[3]))
     return read(kept[2])
     """}
  ]

  for engine <- [:compiled, :interpreted], relay <- @relays, {name, script} <- @catches do
    @tag engine: engine, relay: relay, script: script
    test "#{engine}, #{relay} by the host: #{name}", %{engine: engine, relay: relay, script: script} do
      {result, counts} = counting(fn -> run(engine, relay, script) end)

      assert result == [@read]
      assert counts.minor > 0
      assert counts.major > 0
    end
  end

  test "the host reads the value it caught after running more Lua" do
    lua =
      Lua.set!(load(:compiled), [:relay], fn _, lua ->
        {:error, error, lua} = Lua.call_function(lua, [:fail], [])
        {_, lua} = Lua.call_function!(lua, [:churn], [])
        {result, lua} = Lua.call_function!(lua, [:read], [error.value])
        {result, lua}
      end)

    {result, counts} = counting(fn -> Lua.eval!(lua, "return relay()") end)

    assert {[@read], _lua} = result
    assert counts.minor > 0
    assert counts.major > 0
  end

  defp run(engine, relay, script) do
    lua = Lua.set!(load(engine), [:relay], fn _, lua -> relay(relay, lua) end)
    {result, _lua} = Lua.eval!(lua, chunk(script, engine))
    result
  end

  # The value is held by the host alone while it runs more Lua.
  defp relay(:as_reason, lua) do
    {:error, error, lua} = Lua.call_function(lua, [:fail], [])
    {_, lua} = Lua.call_function!(lua, [:churn], [])
    {:error, error.value, lua}
  end

  defp relay(:after_eval, lua) do
    {:error, error, lua} = Lua.call_function(lua, [:fail], [])
    {_, lua} = Lua.eval!(lua, "churn() local t = {} churn()")
    {:error, error.value, lua}
  end

  # A second host function between, which rescues and runs more Lua before
  # the value is passed on.
  defp relay(:rescued_nested, lua) do
    lua =
      Lua.set!(lua, [:inner], fn _, lua ->
        {:error, error, lua} = Lua.call_function(lua, [:fail], [])
        {:error, error.value, lua}
      end)

    {:error, error, lua} = Lua.call_function(lua, [:inner], [])
    {_, lua} = Lua.call_function!(lua, [:churn], [])
    {:error, error.value, lua}
  end

  # The message `Lua.call_function!/3` raises is all the script gets, whatever
  # is collected.
  test "call_function! in a host function hands the script a message" do
    lua = Lua.set!(load(:compiled), [:relay], fn _, lua -> Lua.call_function!(lua, [:fail], []) end)

    assert {[false, message], _lua} = Lua.eval!(lua, "local ok, e = pcall(relay) churn() return ok, e")
    assert message =~ "error object is a table value"
  end

  defp load(engine) do
    {_, lua} = Lua.eval!(Lua.new(@eager), chunk(@setup_script, engine))
    lua
  end

  # Runs `fun` and counts the collections it made. Handlers run in the process
  # that emits, and other tests collect at the same time.
  defp counting(fun) do
    handler = make_ref()
    :telemetry.attach(handler, [:lua, :gc, :stop], &__MODULE__.count/4, self())

    try do
      result = fun.()
      {result, drain(%{minor: 0, major: 0})}
    after
      :telemetry.detach(handler)
    end
  end

  defp drain(counts) do
    receive do
      {:collected, mode} -> drain(Map.update!(counts, mode, &(&1 + 1)))
    after
      0 -> counts
    end
  end

  def count(_event, _measurements, %{mode: mode}, test) do
    if self() == test, do: send(test, {:collected, mode})
  end

  defp chunk(source, engine) do
    {:ok, chunk} = Lua.parse_chunk(source)

    case engine do
      :compiled -> chunk
      :interpreted -> %{chunk | prototype: without_bytecode(chunk.prototype)}
    end
  end

  defp without_bytecode(prototype) do
    %{prototype | bytecode: nil, prototypes: Enum.map(prototype.prototypes, &without_bytecode/1)}
  end
end
