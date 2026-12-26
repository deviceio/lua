defmodule Lua.Compiler.NestingTest do
  use ExUnit.Case, async: true

  # Each shape repeats one construct `n` times; `levels` is what that costs.
  defp nested(:blocks, n), do: String.duplicate("do ", n) <> String.duplicate("end ", n)
  defp nested(:parens, n), do: "return " <> String.duplicate("(", n) <> "1" <> String.duplicate(")", n)
  defp nested(:sums, n), do: "return " <> String.duplicate("(", n) <> "1" <> String.duplicate("+1)", n)
  defp nested(:fields, n), do: "return " <> String.duplicate("(", n) <> "a" <> String.duplicate(".b)", n)
  defp nested(:tables, n), do: "return " <> String.duplicate("{", n) <> String.duplicate("}", n)
  defp nested(:unary, n), do: "return " <> String.duplicate("not ", n) <> "x"
  defp nested(:concat, n), do: "return 'a'" <> String.duplicate(" .. 'a'", n)
  defp nested(:targets, n), do: "local a " <> String.duplicate("a, ", n) <> "a = 1"

  defp nested(:functions, n) do
    String.duplicate("return function() ", n) <> String.duplicate("end ", n)
  end

  defp nested(:calls, n), do: "local f " <> String.duplicate("f(", n) <> String.duplicate(")", n)
  defp nested(:keys, n), do: "local t return " <> String.duplicate("t[", n) <> "1" <> String.duplicate("]", n)

  # The most repetitions that fit in 20 levels.
  @fits [
    blocks: 20,
    parens: 18,
    sums: 17,
    fields: 18,
    tables: 19,
    unary: 18,
    concat: 18,
    targets: 18,
    functions: 10,
    calls: 20,
    keys: 18
  ]

  for {shape, n} <- @fits do
    test "#{shape} are refused past the limit and accepted at it" do
      lua = Lua.new(max_nesting_depth: 20)

      assert {:ok, _chunk} = compile(lua, nested(unquote(shape), unquote(n)))

      assert {:error, message} = compile(lua, nested(unquote(shape), unquote(n) + 1))
      assert message =~ "too many C levels (limit is 20)"
    end
  end

  defp compile(lua, source) do
    {chunk, _lua} = Lua.load_chunk!(lua, source)
    {:ok, chunk}
  rescue
    error in Lua.CompilerException -> {:error, Exception.message(error)}
  end

  # Every place the grammar takes an expression; `@` marks it.
  @positions [
    "return @",
    "local a = @",
    "local a, b = 1, @",
    "a = @",
    "a.b = @",
    "a[@] = 1",
    "f(@)",
    "f(1, @)",
    "o:m(@)",
    "return a[@]",
    "return {@}",
    "return {1, @}",
    "return {x = @}",
    "return {[@] = 1}",
    "return {[1] = @}",
    "if @ then end",
    "if x then elseif @ then end",
    "while @ do end",
    "repeat until @",
    "for i = @, 2 do end",
    "for i = 1, @ do end",
    "for i = 1, 2, @ do end",
    "for k in @ do end",
    "for k in a, @ do end",
    "return function() return @ end",
    "return 1 + @",
    "return -@"
  ]

  for position <- @positions do
    test "an expression counts wherever it stands: #{position}" do
      lua = Lua.new(max_nesting_depth: 20)
      source = String.replace(unquote(position), "@", String.duplicate("(", 30) <> "1" <> String.duplicate(")", 30))

      assert {:error, message} = compile(lua, source)
      assert message =~ "too many C levels"
      assert {:ok, _chunk} = compile(Lua.new(), source)
    end
  end

  test "chains that lean left and elseif branches add no levels" do
    lua = Lua.new(max_nesting_depth: 5)

    sources = [
      "local a = 1 return a" <> String.duplicate(" + a", 100),
      "local a return a" <> String.duplicate(".b", 100),
      "local a a" <> String.duplicate("()", 100),
      "if x then " <> String.duplicate("elseif x then ", 100) <> "end",
      String.duplicate("do end ", 100)
    ]

    for source <- sources, do: assert({:ok, _chunk} = compile(lua, source))
  end

  test "the error names the line of the first level too many" do
    source = "do\n  do\n    do\n    end\n  end\nend"

    assert {:error, [error]} = Lua.Parser.parse_structured(source, max_nesting_depth: 2)
    assert error.message == "too many C levels (limit is 2)"
    assert error.position.line == 3
  end

  test "stops at the limit without reading the rest of the source" do
    # The source after the limit is not valid Lua, so reaching it would report that.
    assert {:error, [error]} = Lua.Parser.parse_structured("do do do ) ) )", max_nesting_depth: 2)
    assert error.message == "too many C levels (limit is 2)"
  end

  test "the limit is 200 by default" do
    assert {:ok, _chunk} = compile(Lua.new(), nested(:parens, 198))

    assert {:error, message} = compile(Lua.new(), nested(:parens, 199))
    assert message =~ "too many C levels (limit is 200)"
  end

  test ":infinity turns the limit off" do
    assert {:ok, _chunk} = compile(Lua.new(max_nesting_depth: :infinity), nested(:parens, 1_000))
  end

  test "rejects a limit that is not a positive integer or :infinity" do
    for bad <- [0, -1, 1.5, "20", nil] do
      assert_raise ArgumentError, ~r/max_nesting_depth/, fn -> Lua.new(max_nesting_depth: bad) end
    end
  end

  test "eval! raises a compiler exception" do
    assert_raise Lua.CompilerException, ~r/too many C levels/, fn ->
      Lua.eval!(Lua.new(max_nesting_depth: 2), "do do do end end end")
    end
  end

  test "load returns the message" do
    lua = Lua.sandbox(Lua.new(max_nesting_depth: 5, exclude: [[:load]]), [:os, :exit])

    assert {[nil, message], _lua} =
             Lua.eval!(lua, "return load(string.rep('do ', 10) .. string.rep('end ', 10))")

    assert message =~ "too many C levels (limit is 5)"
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
