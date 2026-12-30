defmodule Lua.FragmentRoundTwoFindingsTest do
  @moduledoc """
  What the second review of `~LUA` templates found. Each test states the
  behavior that is wanted.
  """
  use ExUnit.Case, async: true

  import Lua, only: [sigil_LUA: 2]

  alias Lua.Fragment
  alias Lua.Test.Encoder.Wrapper

  # Runs `fun` with a heap limit of about 400 MB, so a failure cannot take the node.
  defp bounded(fun, wait \\ 20_000) do
    me = self()
    limit = %{size: 50_000_000, kill: true, error_logger: false}
    {pid, ref} = :erlang.spawn_opt(fn -> send(me, {:result, fun.()}) end, [:monitor, max_heap_size: limit])

    receive do
      {:result, result} -> Process.demonitor(ref, [:flush]) && result
      {:DOWN, ^ref, _, _, reason} -> {:died, reason}
    after
      wait -> Process.exit(pid, :kill) && :timeout
    end
  end

  # The value of a fragment, or the exception it raised.
  defp tried(fun) do
    fun.()
  rescue
    error -> error.__struct__
  end

  describe "a table fragment with both kinds of field, inside a value" do
    test "a positional field first" do
      mixed = ~LUA|{1, k = 2}|

      assert {[1, 2, 1, nil], _} =
               Lua.eval!(~LUA|local t = #{[mixed]} return t[1][1], t[1].k, #t[1], t[1][2]|)
    end

    test "a named field first" do
      mixed = ~LUA|{k = 2, 1}|
      assert {[1, 2], _} = Lua.eval!(~LUA|local t = #{%{a: mixed}} return t.a[1], t.a.k|)
    end

    test "from an encoder" do
      value = %Wrapper{value: ~LUA|{1, k = 2}|}
      assert {[2], _} = Lua.eval!(~LUA|local t = #{value} return t.k|)
    end
  end

  describe "pieces nested too deep for the state" do
    defp nested(levels), do: Enum.reduce(1..levels, ~LUA|1|, fn _, inner -> ~LUA|{op = "not", arg = #{inner}}| end)

    test "are refused without printing them" do
      program = ~LUA|return #{nested(2_000)}|
      {time, result} = :timer.tc(fn -> bounded(fn -> Lua.new() |> Lua.eval(program) |> elem(0) end) end, :millisecond)

      assert result == :error
      assert time < 1_000
    end
  end

  describe "a piece used twice at each level" do
    test "in a statement hole" do
      result =
        bounded(fn ->
          tried(fn -> Enum.reduce(1..30, ~LUA|x = 1|, fn _, piece -> ~LUA|#{[piece, piece]}| end).kind end)
        end)

      refute match?({:died, _}, result)
    end

    # Each piece is built in the bounded process: sending it there would copy it whole.
    test "in a list of pieces" do
      result =
        bounded(fn ->
          pieces = Enum.reduce(1..30, [~LUA|x = 1|], fn _, pieces -> [pieces, pieces] end)
          tried(fn -> Lua.new() |> Lua.eval(pieces) |> elem(0) end)
        end)

      refute match?({:died, _}, result)
    end

    test "given a label" do
      result =
        bounded(fn ->
          piece = Enum.reduce(1..30, ~LUA|x = 1|, fn _, piece -> ~LUA"if a then #{piece} else #{piece} end" end)
          tried(fn -> Fragment.label(piece, "step").kind end)
        end)

      refute match?({:died, _}, result)
    end

    test "as a table in a template compiled with its module" do
      result =
        bounded(fn ->
          table = Enum.reduce(1..30, ~LUA|1|, fn _, inner -> ~LUA|{#{inner}, #{inner}}| end)
          tried(fn -> Lua.new() |> Lua.eval(~LUA|return #{[table]}|) |> elem(0) end)
        end)

      assert result in [:error, Lua.Fragment.Error]
    end
  end

  test "a large map in a hole is charged each time it is made" do
    map = Map.new(1..20_000, &{"k#{&1}", &1})
    program = ~LUA|for i = 1, 20 do local t = #{map} end return 1|

    # The same number of positional values stops at the first.
    assert_raise Lua.RuntimeException, ~r/instruction budget exceeded/, fn ->
      Lua.eval!(Lua.new(max_instructions: 1_000), program)
    end
  end

  test "an error in a function that another program defined does not name the caller's template" do
    {_, lua} = Lua.eval!(Lua.new(), Fragment.label(~LUA|function shared() error("no") end|, "library"))

    assert {:error, error, _} = Lua.eval(lua, Fragment.label(~LUA|shared()|, "caller"))
    refute match?(%{label: "caller"}, error.origin)
  end

  test "a goto into the scope of a local says where" do
    piece = Fragment.parse!("goto a\nlocal x\n::a::\nprint(x)", file: "rule.lua")
    assert {:error, %{file: "rule.lua", line: 1}} = Fragment.compile(piece)
  end
end
