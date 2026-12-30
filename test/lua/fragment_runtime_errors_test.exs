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

    assert %{source: "template-" <> _, line: 1} = error
    assert error.origin == %{file: Path.relative_to_cwd(__ENV__.file), line: line, label: nil}
    assert Exception.message(error) =~ "written at test/lua/fragment_runtime_errors_test.exs:#{line}"
  end

  test "pcall does not see the host's file" do
    {[message], _} = Lua.eval!(~LUA[local ok, e = pcall(error, #{"boom"}); return e])
    refute message =~ "test/lua"

    {[message], _} = Lua.eval!(~LUA[local ok, e = pcall(function() error(#{"boom"}) end); return e])
    assert message =~ ~r/^template-[0-9a-f]{8}:1: boom$/
  end

  test "one template run for several steps: the step is named, from the printed program" do
    error = fail!([~LUA"stop = 'check'" | steps()])

    assert %{source: "program-" <> _, origin: %{label: "check"}} = error
    assert Exception.message(error) =~ ~r/at program-[0-9a-f]{8}:/
    assert Exception.message(error) =~ ~s|, step "check"|
  end

  test "two files: each error names its own" do
    first = Fragment.parse!("local x = 1", file: "lib/first.ex")
    second = Fragment.parse!("\n\nerror('boom')", file: "lib/second.ex")
    error = fail!([first, second])

    assert "program-" <> _ = error.source
    assert error.origin == %{file: "lib/second.ex", line: 3, label: nil}
  end

  test "parsed text without a file keeps its own lines" do
    assert %{line: 3, source: "template-" <> _} = fail!(Fragment.parse!("local x\n\nerror('boom')"))
  end

  test "a name given with source: goes with that text's lines" do
    error = fail!(~LUA[error(#{"boom"})], source: "rules")

    assert %{source: "rules", line: 1} = error
    assert error.origin.file =~ "fragment_runtime_errors_test.exs"
  end

  test "a compiled program says the same" do
    program = Fragment.compile!([~LUA"stop = 'load'" | steps()], source: "flow")

    assert %{source: "flow", origin: %{label: "load"}} = fail!(program)
  end

  test "eval/3 says the same" do
    assert {:error, %{origin: %{label: "load"}}, _} =
             Lua.eval(Lua.new(), [~LUA"stop = 'load'" | steps()])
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

  test "programs written in different places do not share a name" do
    name = fn piece -> fail!(piece).source end
    first = Fragment.parse!("error('x')", file: "lib/first.ex")

    assert name.(first) == name.(first)
    refute name.(first) == name.(Fragment.parse!("error('x')", file: "lib/second.ex"))
    refute name.(first) == name.(Fragment.label(first, "other"))
  end

  test "a prepared template that is labelled is named as one compiled when run" do
    piece = Fragment.label(~LUA[local x = #{1} error('x')], "step")
    assert Fragment.prepared?(piece)

    plain = %{piece | prepared: nil}
    assert Map.take(fail!(piece), [:source, :origin]) == Map.take(fail!(plain), [:source, :origin])
    assert fail!(piece).call_stack == fail!(plain).call_stack
  end

  test "a script cannot name its own text after a program to take its origin" do
    {_, lua} = Lua.eval!(Lua.new(), Fragment.parse!("function f() end", file: "lib/check.ex"))
    %{source: name} = fail!(Fragment.parse!("error('x')", file: "lib/check.ex"))

    script = "local f = load(\"error('forged')\", '=#{name}') f()"

    for run <- [script, Fragment.parse!(script, file: "lib/check.ex")] do
      error = assert_raise Lua.RuntimeException, fn -> Lua.eval!(lua, run) end
      refute error.source == name
      assert error.origin == nil
    end
  end

  describe "a function left behind by another program" do
    defp library do
      {_, lua} =
        Lua.eval!(Lua.new(), Fragment.parse!("function check(v)\n  error(v)\nend\n", file: "lib/check.ex"))

      lua
    end

    defp caller(text), do: Fragment.parse!(text, file: "lib/caller.ex")

    test "is not reported as written in the caller" do
      piece = caller("local a = 1\ncheck('bad')")

      for run <- [&Lua.eval!/2, fn lua, piece -> raise elem(Lua.eval(lua, piece), 1) end] do
        assert %{line: 2, origin: nil} = assert_raise(Lua.RuntimeException, fn -> run.(library(), piece) end)
      end
    end

    test "nor when the host calls a function of the caller which calls it" do
      {_, lua} = Lua.eval!(library(), caller("function go()\n  check('bad')\nend"))

      assert {:error, %{origin: nil}, _} = Lua.call_function(lua, :go, [])
      assert %{origin: nil} = assert_raise(Lua.RuntimeException, fn -> Lua.call_function!(lua, :go, []) end)
    end

    test "nor after a protected call has unwound past its definition" do
      text = "pcall(function()\n  function other() end\n  error('x')\nend)\ncheck('bad')"

      assert %{origin: nil} = assert_raise(Lua.RuntimeException, fn -> Lua.eval!(library(), caller(text)) end)
    end

    test "the caller's own lines outside those of the functions keep their origin" do
      piece = caller("\n\n\n\n\nerror('mine')")

      assert %{origin: %{file: "lib/caller.ex", line: 6}} =
               assert_raise(Lua.RuntimeException, fn -> Lua.eval!(library(), piece) end)
    end

    test "an error from an evaluation inside a host function is not placed in the outer program" do
      lua =
        Lua.set!(library(), [:inner], fn _, inner ->
          Lua.eval!(inner, Fragment.parse!("\ncheck('in')", file: "lib/inner.ex"))
        end)

      assert %{origin: nil} =
               assert_raise(Lua.RuntimeException, fn -> Lua.eval!(lua, caller("local a\ninner()")) end)
    end

    # The function that failed has to bring its own origins with it, which needs
    # the line numbers of runtime errors.
    @tag skip: "origins travel with the source name only"
    test "names the file and line it was written at" do
      error = assert_raise(Lua.RuntimeException, fn -> Lua.eval!(library(), caller("local a = 1\ncheck('bad')")) end)

      assert %{file: "lib/check.ex", line: 2} = error.origin
    end
  end

  # Neither has a line to look up.
  describe "an error that does not name its line" do
    @tag skip: "needs the line numbers of runtime errors"
    test "an index error inside a Lua function" do
      line = __ENV__.line + 1
      piece = ~LUA[local function f(t) return t.a.b end return f(#{%{}})]

      assert %{origin: %{line: ^line}} = fail!(piece)
    end

    @tag skip: "needs the line numbers of runtime errors"
    test "an Elixir raise in a host function" do
      lua = Lua.set!(Lua.new(), [:boom], fn _ -> raise "boom" end)
      line = __ENV__.line + 1
      piece = ~LUA[local a = #{1} boom()]

      assert %{origin: %{line: ^line}} = assert_raise(Lua.RuntimeException, fn -> Lua.eval!(lua, piece) end)
    end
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
