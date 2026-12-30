defmodule Lua.FilesNestedPropertyTest do
  @moduledoc """
  Scripts that open, use and drop files inside calls a host function makes,
  stopped in every way, leave no reference that names nothing, and do the same
  whether or not anything is collected.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Lua.Sandbox
  alias Lua.TestStorage

  @slots 1..3
  @userdata 4

  # What a host function does with the Lua it is given:
  #   plain      returns its state, and lets whatever stops it go on
  #   careful    catches a throw or an exit and returns as if nothing happened
  #   translate  turns a throw or an exit into an exception with the same trace
  #   cleanup    on a throw or an exit runs more Lua, which fails, and raises
  #              that error with the first trace
  #   report     takes an error as a value and raises it itself
  @hosts [:plain, :careful, :translate, :cleanup, :report]

  defp slot, do: integer(@slots)
  defp path, do: map(integer(0..2), &"/f#{&1}")

  defp simple do
    one_of([
      tuple({constant(:open), slot(), path(), member_of(~w(w a r w+ r+))}),
      tuple({constant(:write), slot()}),
      tuple({constant(:read), slot()}),
      tuple({constant(:close), slot()}),
      tuple({constant(:drop), slot()}),
      tuple({constant(:default), member_of(~w(output input)), path()}),
      tuple({constant(:default_is), member_of(~w(output input)), slot()}),
      tuple({constant(:close_default), member_of(~w(output input))}),
      constant(:write_default),
      tuple({constant(:userdata), integer(1..@userdata)}),
      constant(:collect),
      constant(:collect_from_host)
    ])
  end

  defp steps(0), do: list_of(simple(), max_length: 6)

  defp steps(depth) do
    list_of(frequency([{4, simple()}, {1, nested(depth - 1)}]), max_length: 6)
  end

  defp nested(depth) do
    tuple({
      constant(:nested),
      member_of(@hosts),
      steps(depth),
      member_of([nil, ~S[error("boom")], "stop_exit()", "stop_throw()"]),
      list_of(simple(), max_length: 6)
    })
  end

  defp source({:open, slot, path, mode}), do: ~s|v[#{slot}] = io.open("#{path}", "#{mode}")|
  defp source({:write, slot}), do: "if io.type(v[#{slot}]) == 'file' then v[#{slot}]:write('x') end"
  defp source({:read, slot}), do: "if io.type(v[#{slot}]) == 'file' then log(v[#{slot}]:read(2)) end"
  defp source({:close, slot}), do: "if io.type(v[#{slot}]) == 'file' then v[#{slot}]:close() end"
  defp source({:drop, slot}), do: "v[#{slot}] = nil"
  defp source({:default, which, path}), do: ~s|pcall(io.#{which}, "#{path}")|
  defp source({:default_is, which, slot}), do: "if io.type(v[#{slot}]) == 'file' then io.#{which}(v[#{slot}]) end"
  defp source({:close_default, which}), do: "if io.type(io.#{which}()) == 'file' then io.#{which}():close() end"
  defp source(:write_default), do: "if io.type(io.output()) == 'file' then io.write('y') end"
  defp source({:userdata, n}), do: "u[#{n}] = new_userdata()"
  defp source(:collect), do: "collectgarbage()"
  defp source(:collect_from_host), do: "collect()"

  defp source({:nested, host, steps, ending, cleanup}) do
    "pcall(#{host}, function()\n#{source(steps)}\n#{ending}\nend, function()\n#{source(cleanup)}\nerror('cleanup')\nend)\nlook()"
  end

  defp source(steps) when is_list(steps), do: Enum.map_join(steps, "\n", &(source(&1) <> "\nlook()"))

  # `look` records what every name a script has for a file or a userdata is.
  defp script(steps) do
    names =
      Enum.map_join(Enum.map(@slots, &"v[#{&1}]") ++ Enum.map(1..@userdata, &"u[#{&1}]"), ", ", fn name ->
        "#{name} ~= nil, io.type(#{name}) or 'no file'"
      end)

    """
    v, u = {}, {}
    function look() see(io.type(io.output()) or 'no file', io.type(io.input()) or 'no file', #{names}) end
    #{source(steps)}
    return v[1], v[2], v[3], u[1], u[2], u[3], u[4], io.output(), io.input()
    """
  end

  defp run(script, opts) do
    storage = TestStorage.new(%{"/f0" => "zero\n", "/f1" => "one\n"})

    lua =
      [sandbox: Sandbox.files(storage), stdout: fn _ -> :ok end]
      |> Keyword.merge(opts)
      |> Lua.new()
      |> Lua.set!([:log], &record(:read, &1))
      |> Lua.set!([:see], &record(:seen, &1))
      |> Lua.set!([:new_userdata], fn _args, state ->
        {ref, state} = Lua.encode!(state, {:userdata, :plain})
        {[ref], state}
      end)
      |> Lua.set!([:collect], fn _args, state -> {[], Lua.gc(state)} end)
      |> Lua.set!([:stop_exit], fn _args -> exit(:gone) end)
      |> Lua.set!([:stop_throw], fn _args -> throw(:thrown) end)
      |> set_hosts()

    ending =
      try do
        {returned, lua} = Lua.eval!(lua, script, decode: false)
        held = [lua.state.cold.files.input, lua.state.cold.files.output | returned]
        {:returned, for({:udref, id} <- held, not is_map_key(lua.state.userdata, id), do: id)}
      catch
        # A host function that lets a throw or an exit go on ends the script.
        kind, reason when kind in [:exit, :throw] -> {kind, reason}
      end

    %{ending: ending, log: logged(), writes: TestStorage.writes(storage)}
  end

  defp record(kind, values) do
    send(self(), {kind, values})
    []
  end

  defp logged do
    receive do
      {kind, values} when kind in [:read, :seen] -> [{kind, values} | logged()]
    after
      0 -> []
    end
  end

  defp set_hosts(lua) do
    Enum.reduce(@hosts, lua, fn host, lua ->
      Lua.set!(lua, [host], fn [f, cleanup], state -> host(host, state, f, cleanup) end)
    end)
  end

  defp host(:plain, state, f, _cleanup), do: call(state, f)

  defp host(:careful, state, f, _cleanup) do
    call(state, f)
  catch
    kind, _reason when kind in [:exit, :throw] -> {[], state}
  end

  defp host(:translate, state, f, _cleanup) do
    call(state, f)
  catch
    kind, _reason when kind in [:exit, :throw] -> reraise RuntimeError, [message: "stopped"], __STACKTRACE__
  end

  defp host(:cleanup, state, f, cleanup) do
    call(state, f)
  catch
    kind, _reason when kind in [:exit, :throw] ->
      stacktrace = __STACKTRACE__

      try do
        call(state, cleanup)
      rescue
        error -> reraise error, stacktrace
      end
  end

  defp host(:report, state, f, _cleanup) do
    case Lua.call_function(state, f, []) do
      {:ok, _returned, state} -> {[], state}
      {:error, error, _state} -> raise error
    end
  end

  defp call(state, f) do
    {_returned, state} = Lua.call_function!(state, f, [])
    {[], state}
  end

  property "no reference names nothing, and collecting changes nothing" do
    check all(
            steps <- steps(2),
            minor_after <- member_of([1, 3]),
            max_runs: 1000
          ) do
      script = script(steps)
      uncollected = run(String.replace(script, ~r/\bcollect(garbage)?\(\)\n/, "\n"), [])

      # Nothing returned is a reference that names nothing.
      assert match?({:returned, []}, uncollected.ending) or elem(uncollected.ending, 0) != :returned, script
      assert_names(uncollected.log, script)
      assert run(script, gc: :auto, gc_minor_after: minor_after) == uncollected, script
    end
  end

  # The defaults are always files, a name for a file is one, and a name for a
  # userdata of the host's is not.
  defp assert_names(log, script) do
    for {:seen, [output, input | names]} <- log do
      assert output != "no file" and input != "no file", script
      {files, userdata} = names |> Enum.chunk_every(2) |> Enum.split(Enum.max(@slots))
      assert Enum.all?(files, fn [set?, type] -> not set? or type != "no file" end), script
      assert Enum.all?(userdata, fn [_set?, type] -> type == "no file" end), script
    end
  end
end
