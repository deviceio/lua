defmodule Lua.Compiler.NestingTest do
  use ExUnit.Case, async: true

  # `levels` counts the chunk itself as the first one.
  defp nested(:blocks, levels), do: String.duplicate("do ", levels - 1) <> String.duplicate("end ", levels - 1)
  defp nested(:tables, levels), do: "return " <> String.duplicate("{", levels - 1) <> String.duplicate("}", levels - 1)
  defp nested(:unary, levels), do: "return " <> String.duplicate("not ", levels - 1) <> "x"
  defp nested(:concat, levels), do: "return 'a'" <> String.duplicate(" .. 'a'", levels - 1)

  defp nested(:functions, levels) do
    "return " <> String.duplicate("function() return ", levels - 1) <> "1" <> String.duplicate(" end", levels - 1)
  end

  defp nested(:calls, levels), do: "local f " <> String.duplicate("f(", levels - 1) <> String.duplicate(")", levels - 1)

  defp nested(:keys, levels),
    do: "local t return " <> String.duplicate("t[", levels - 1) <> "1" <> String.duplicate("]", levels - 1)

  for shape <- [:blocks, :tables, :unary, :concat, :functions, :calls, :keys] do
    test "#{shape} are refused past the limit and accepted at it" do
      lua = Lua.new(max_nesting_depth: 20)

      assert {:ok, _chunk} = compile(lua, nested(unquote(shape), 20))
      assert {:error, "too many C levels (limit is 20)"} = compile(lua, nested(unquote(shape), 21))
    end
  end

  defp compile(lua, source) do
    {chunk, _lua} = Lua.load_chunk!(lua, source)
    {:ok, chunk}
  rescue
    error in Lua.CompilerException -> {:error, Enum.join(error.errors)}
  end

  test "chains that lean left, elseif branches and parentheses add no levels" do
    lua = Lua.new(max_nesting_depth: 5)

    sources = [
      "local a = 1 return a" <> String.duplicate(" + a", 100),
      "local a return a" <> String.duplicate(".b", 100),
      "local a a" <> String.duplicate("()", 100),
      "if x then " <> String.duplicate("elseif x then ", 100) <> "end",
      "return " <> String.duplicate("(", 100) <> "1" <> String.duplicate(")", 100)
    ]

    for source <- sources, do: assert({:ok, _chunk} = compile(lua, source))
  end

  test "there is no limit by default" do
    assert {:ok, _chunk} = compile(Lua.new(), nested(:blocks, 1_000))
  end

  test "rejects a limit that is not a positive integer or :infinity" do
    for bad <- [0, -1, 1.5, "20", nil] do
      assert_raise ArgumentError, ~r/max_nesting_depth/, fn -> Lua.new(max_nesting_depth: bad) end
    end
  end

  test "eval! raises a compiler exception" do
    assert_raise Lua.CompilerException, ~r/too many C levels/, fn ->
      Lua.eval!(Lua.new(max_nesting_depth: 2), "do do end end")
    end
  end

  test "load returns the message" do
    lua = Lua.sandbox(Lua.new(max_nesting_depth: 5, exclude: [[:load]]), [:os, :exit])

    assert {[nil, "too many C levels (limit is 5)"], _lua} =
             Lua.eval!(lua, "return load(string.rep('do ', 10) .. string.rep('end ', 10))")
  end

  test "load returns the message of a goto error" do
    lua = Lua.new(exclude: [[:load]])

    assert {[nil, message], _lua} = Lua.eval!(lua, "return load('goto nowhere')")
    assert message =~ "no visible label"
  end

  @tag :tmp_dir
  test "require refuses a module nested too deeply", %{tmp_dir: tmp_dir} do
    File.write!(Path.join(tmp_dir, "deep.lua"), nested(:blocks, 10))
    sandbox = Lua.Sandbox.require_from(Path.join(tmp_dir, "?.lua"))
    lua = Lua.new(max_nesting_depth: 5, sandbox: sandbox)

    assert {[false, message], _lua} = Lua.eval!(lua, "return pcall(require, 'deep')")
    assert message =~ "too many C levels (limit is 5)"
  end
end
