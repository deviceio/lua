defmodule Lua.EvalTest do
  use ExUnit.Case, async: true

  import Lua

  alias Lua.CompilerException
  alias Lua.RuntimeException

  describe "a script that succeeds" do
    test "returns the values eval!/3 returns, and the state" do
      script = "x = 1 return 1, 'two', {a = {b = true}}, print"

      assert {:ok, values, lua} = Lua.eval(Lua.new(), script)
      assert {^values, _lua} = Lua.eval!(Lua.new(), script)
      assert Lua.get!(lua, [:x]) == 1
    end

    test "takes decode: false" do
      assert {:ok, [table], lua} = Lua.eval(Lua.new(), "return {a = 1}", decode: false)
      assert Lua.decode!(lua, table) == [{"a", 1}]
    end

    test "takes a chunk" do
      {chunk, lua} = Lua.load_chunk!(Lua.new(), "return 2 + 2")

      assert {:ok, [4], _lua} = Lua.eval(lua, chunk)
      assert {:ok, [4], _lua} = Lua.eval(lua, ~LUA[return 2 + 2]c)
    end
  end

  describe "a script that raises" do
    test "a table can be decoded with the returned state" do
      assert {:error, %RuntimeException{} = e, lua} = Lua.eval(Lua.new(), ~LUA[error({code = "forbidden"})])

      assert e.kind == :error
      assert e.state == nil
      assert Lua.decode!(lua, e.value) == [{"code", "forbidden"}]
    end

    test "nested tables can be decoded" do
      script = ~S|error({error = {code = 403, tags = {"a", "b"}}})|

      assert {:error, e, lua} = Lua.eval(Lua.new(), script)

      assert [{"error", error}] = Lua.decode!(lua, e.value)
      assert Enum.sort(error) == [{"code", 403}, {"tags", [{1, "a"}, {2, "b"}]}]
    end

    test "a table raised by a chunk can be decoded" do
      assert {:error, e, lua} = Lua.eval(Lua.new(), ~LUA[error({1})]c)
      assert Lua.decode!(lua, e.value) == [{1, 1}]
    end

    test "a string" do
      assert {:error, e, _lua} = Lua.eval(Lua.new(), "error('boom', 0)")
      assert e.value == "boom"
      assert Exception.message(e) =~ "boom"
    end

    test "keeps what it did before the error, and the state can be used again" do
      script = "count = 1 function bump() count = count + 1 return count end error({})"

      assert {:error, _e, lua} = Lua.eval(Lua.new(), script)
      assert {:ok, [2], lua} = Lua.call_function(lua, [:bump], [])
      assert {:ok, [3], _lua} = Lua.eval(lua, "return bump()")
    end

    test "a raised table survives automatic collection" do
      lua = Lua.new(gc: :auto)

      assert {:error, e, lua} = Lua.eval(lua, "local t = {} for i = 1, 20000 do t[i] = {i} end error({code = 1})")
      assert Lua.decode!(lua, e.value) == [{"code", 1}]
    end

    test "what the failed script left unreferenced is collected under gc: :auto" do
      lua = Lua.new(gc: :auto)
      script = "local t = {} for i = 1, 1000 do t[i] = {i} end error('x')"

      assert {:error, %RuntimeException{}, after_error} = Lua.eval(lua, script)
      assert map_size(after_error.state.tables) <= map_size(lua.state.tables)
    end

    test "reports the location eval!/3 reports" do
      scripts = [
        "local x = 1\nerror({})",
        "local x = 1\nerror('boom')",
        "local t\n\nreturn t.field",
        "return 1 + {}",
        "assert(false, 'no')",
        "string.rep()",
        "function f()\n  error('deep')\nend\nf()"
      ]

      for script <- scripts do
        raised = assert_raise RuntimeException, fn -> Lua.eval!(Lua.new(), script, source: "s.lua") end
        assert {:error, e, _lua} = Lua.eval(Lua.new(), script, source: "s.lua")

        assert {e.line, e.source, e.kind, Exception.message(e)} ==
                 {raised.line, raised.source, raised.kind, Exception.message(raised)}
      end
    end

    test "returns an error raised by a host function" do
      lua = Lua.set!(Lua.new(), [:fail], fn _args -> raise "host failure" end)

      assert {:error, %RuntimeException{} = e, lua} = Lua.eval(lua, "seen = true fail()")
      assert Exception.message(e) =~ "host failure"
      assert Lua.get!(lua, [:seen])
    end

    test "returns an error when the result cannot be decoded, keeping the writes" do
      lua = Lua.new(max_decode_nodes: 2)

      assert {:error, %RuntimeException{} = e, lua} = Lua.eval(lua, "seen = true return {1, 2, 3}")
      assert Exception.message(e) =~ "max_decode_nodes"
      assert Lua.get!(lua, [:seen])
    end
  end

  describe "a script that does not compile" do
    test "returns the compiler error and the state it was given" do
      lua = Lua.new()

      assert {:error, %CompilerException{} = e, ^lua} = Lua.eval(lua, "return (")
      assert Exception.message(e) =~ "Failed to compile Lua!"
    end

    test "includes a script over :max_source_bytes" do
      lua = Lua.new(max_source_bytes: 4)

      assert {:error, %CompilerException{}, ^lua} = Lua.eval(lua, "return 1")
    end

    test "keeps the script's writes when source a host function evaluates does not compile" do
      lua = Lua.set!(Lua.new(), [:sub], fn [source], state -> Lua.eval!(state, source) end)

      assert {:error, %CompilerException{}, lua} = Lua.eval(lua, "x = 1 sub('return (')")
      assert Lua.get!(lua, [:x]) == 1
    end
  end

  describe "limits" do
    test "the returned state counts only what that evaluation spent" do
      lua = Lua.new(max_instructions: 10_000)

      assert {:error, %RuntimeException{}, lua} = Lua.eval(lua, "for i = 1, 500 do end error('x')")
      spent = lua.state.instruction_count
      assert spent > 400

      assert {:error, %RuntimeException{}, lua} = Lua.eval(lua, "error('x')")
      assert lua.state.instruction_count < spent
    end

    test "a spent instruction budget is returned, and the next call has a full one" do
      lua = Lua.new(max_instructions: 100)

      assert {:error, e, lua} = Lua.eval(lua, "seen = true while true do end")
      assert e.value == "instruction budget exceeded"
      assert lua.state.instruction_count >= 100
      assert Lua.get!(lua, [:seen])
      assert {:ok, [1], _lua} = Lua.eval(lua, "return 1")
    end

    test "a passed deadline stays passed" do
      lua = Lua.set_deadline(Lua.new(), 0)

      assert {:error, e, lua} = Lua.eval(lua, "while true do end")
      assert e.value == "deadline exceeded"
      assert Lua.deadline(lua) == 0
    end

    test "a memory limit" do
      lua = Lua.new(max_string_bytes: 100)

      assert {:error, e, _lua} = Lua.eval(lua, "return string.rep('a', 1000)")
      assert Exception.message(e) =~ "too large"
    end
  end

  describe "called from a host function" do
    test "the raised table can be decoded, and the outer script goes on with the writes" do
      lua =
        Lua.set!(Lua.new(), [:try], fn [script], state ->
          assert {:error, e, state} = Lua.eval(state, script)
          {[state |> Lua.decode!(e.value) |> List.first() |> elem(1)], state}
        end)

      assert {:ok, ["no", 1], _lua} = Lua.eval(lua, ~S|return try("x = 1 error({'no'})"), x|)
    end

    test "cannot refill the instruction budget" do
      lua =
        Lua.set!(Lua.new(max_instructions: 1_000), [:try], fn _args, state ->
          {_status, _result, state} = Lua.eval(state, "while true do end")
          {[], state}
        end)

      assert {:error, e, _lua} = Lua.eval(lua, "try() for i = 1, 10 do end")
      assert e.value == "instruction budget exceeded"
    end
  end

  test "an unknown option raises" do
    assert_raise ArgumentError, fn -> Lua.eval(Lua.new(), "return 1", nope: true) end
  end
end
