defmodule Lua.FragmentRuntimeErrorsTest do
  @moduledoc "Where a run-time error of a program built from templates says it happened."
  use ExUnit.Case, async: true

  import Lua

  alias Lua.Fragment

  defp fail!(script, opts \\ []), do: assert_raise(Lua.RuntimeException, fn -> Lua.eval!(Lua.new(), script, opts) end)

  defp steps do
    for name <- ["load", "check"] do
      Fragment.label(~LUA"if stop == #{name} then error('boom') end", name)
    end
  end

  test "one template: a script sees its own lines, the host also gets the file's" do
    line = __ENV__.line + 1
    piece = ~LUA[error(#{"boom"})]
    error = fail!(piece)

    assert %{source: "template", line: 1} = error
    assert error.origin == %{file: Path.relative_to_cwd(__ENV__.file), line: line, label: nil}
    assert Exception.message(error) =~ "written at test/lua/fragment_runtime_errors_test.exs:#{line}"
  end

  test "pcall does not see the host's file" do
    {[message], _} = Lua.eval!(~LUA[local ok, e = pcall(error, #{"boom"}); return e])
    refute message =~ "test/lua"

    {[message], _} = Lua.eval!(~LUA[local ok, e = pcall(function() error(#{"boom"}) end); return e])
    assert message == "template:1: boom"
  end

  test "one template run for several steps: the step is named, from the printed program" do
    error = [~LUA"stop = 'check'" | steps()] |> Fragment.join() |> fail!()

    assert %{source: "program", origin: %{label: "check"}} = error
    assert Exception.message(error) =~ ~s|at program:|
    assert Exception.message(error) =~ ~s|, step "check"|
  end

  test "two files: each error names its own" do
    first = Fragment.parse!("local x = 1", file: "lib/first.ex")
    second = Fragment.parse!("\n\nerror('boom')", file: "lib/second.ex")
    error = fail!(Fragment.join([first, second]))

    assert error.source == "program"
    assert error.origin == %{file: "lib/second.ex", line: 3, label: nil}
  end

  test "parsed text without a file keeps its own lines" do
    assert %{line: 3, source: "template"} = fail!(Fragment.parse!("local x\n\nerror('boom')"))
  end

  test "a name given with source: goes with that text's lines" do
    error = fail!(~LUA[error(#{"boom"})], source: "rules")

    assert %{source: "rules", line: 1} = error
    assert error.origin.file =~ "fragment_runtime_errors_test.exs"
  end

  test "a compiled program says the same" do
    program = [~LUA"stop = 'load'" | steps()] |> Fragment.join() |> Fragment.compile!(source: "flow")

    assert %{source: "flow", origin: %{label: "load"}} = fail!(program)
  end

  test "eval/3 says the same" do
    assert {:error, %{origin: %{label: "load"}}, _} =
             Lua.eval(Lua.new(), Fragment.join([~LUA"stop = 'load'" | steps()]))
  end

  test "a loaded chunk keeps where its lines came from" do
    {chunk, lua} = Lua.load_chunk!(Lua.new(), Fragment.label(~LUA[error(#{"boom"})], "only"))

    assert %{origin: %{label: "only"}} = assert_raise(Lua.RuntimeException, fn -> Lua.eval!(lua, chunk) end)
  end

  test "a function the program defined says where it was written when the host calls it" do
    line = __ENV__.line + 1
    piece = Fragment.label(~LUA[function fail() error(#{"boom"}) end], "define")
    {_, lua} = Lua.eval!(Lua.new(), piece)

    error = assert_raise(Lua.RuntimeException, fn -> Lua.call_function!(lua, :fail, []) end)
    assert %{label: "define", line: ^line} = error.origin
    assert Exception.message(error) =~ ~s(step "define")

    assert {:error, %{origin: %{label: "define", line: ^line}}, _} = Lua.call_function(lua, [:fail], [])
  end

  test "a line deep inside a nested function keeps its origin" do
    line = __ENV__.line + 2

    piece = ~LUA"""
    function outer(flag)
      return function()
        if flag then
          error(#{"deep"})
        end
      end
    end

    inner = outer(true)
    """

    {_, lua} = Lua.eval!(Lua.new(), piece)

    assert {:error, %{origin: %{line: at}}, _} = Lua.call_function(lua, :inner, [])
    assert at in line..(line + 7)
  end

  test "a script's own function with the same source name is not given an origin" do
    {_, lua} = Lua.eval!(Lua.new(), "function fail() error('no') end")

    assert {:error, %{origin: nil}, _} = Lua.call_function(lua, :fail, [])
  end

  test "parse_chunk/1 takes every kind of script" do
    piece = ~LUA[return #{1}]
    program = Fragment.compile!(piece)

    for script <- [piece, program, program.chunk, "return 1"] do
      assert {:ok, %Lua.Chunk{}} = Lua.parse_chunk(script)
    end

    assert {:error, %Lua.CompilerException{} = error} = Lua.parse_chunk(Fragment.parse!("1 + 1"))
    assert Exception.message(error) =~ "start it with return"
  end
end
