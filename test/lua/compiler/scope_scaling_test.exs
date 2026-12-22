defmodule Lua.Compiler.ScopeScalingTest do
  use ExUnit.Case, async: true

  alias Lua.AST.Ids
  alias Lua.Compiler.Scope

  # Scope resolution must cost about the same per node however deeply the node
  # is nested. The work is measured in reductions, which count what the process
  # executes and so do not move with the load on the machine. The same large
  # body is wrapped a few and many times over: the wrappers are a small part of
  # the source, so a resolver that walks the body once per level of nesting is
  # several times more expensive for the deeper chunk. `x` is a local of the
  # chunk, not a free name: looking a free name up walks every enclosing
  # function, which grows with depth but does not repeat any work on the body.
  @body String.duplicate("x=1 ", 2_000)
  @shallow 5
  @deep 40

  for {shape, open, close} <- [
        {"for loops holding functions", "for i=1,1 do local f=function() ", "end end "},
        {"while loops holding functions", "while x do local f=function() ", "end end "},
        {"labelled blocks holding functions", "do ::l:: local f=function() ", "end end "},
        {"loops without functions", "for i=1,1 do ", "end "}
      ] do
    test "nesting #{shape} does not multiply the work" do
      shallow = reductions(unquote(open), unquote(close), @shallow)
      deep = reductions(unquote(open), unquote(close), @deep)

      assert deep < shallow * 2,
             "#{@shallow} levels took #{shallow} reductions, #{@deep} levels took #{deep}"
    end
  end

  defp reductions(open, close, depth) do
    source = "local x " <> String.duplicate(open, depth) <> @body <> String.duplicate(close, depth)
    {:ok, chunk} = Lua.Parser.parse(source)
    chunk = Ids.assign(chunk)

    # A fresh process, so no earlier heap or message queue adds to the count.
    fn ->
      {:reductions, before} = Process.info(self(), :reductions)
      {:ok, _state} = Scope.resolve(chunk)
      {:reductions, later} = Process.info(self(), :reductions)
      later - before
    end
    |> Task.async()
    |> Task.await(:infinity)
  end
end
