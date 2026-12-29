defmodule Lua.StdoutTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureIO

  alias Lua.Sandbox

  defp taking(opts \\ []) do
    me = self()
    Lua.new([stdout: &send(me, {:out, &1})] ++ opts)
  end

  defp taken do
    receive do
      {:out, data} -> [data | taken()]
    after
      0 -> []
    end
  end

  test "print goes to the function, and not to the host's stdout" do
    assert capture_io(fn -> Lua.eval!(taking(), ~S[print("a", 2, nil) print()]) end) == ""
    assert taken() == ["a\t2\tnil\n", "\n"]
  end

  test "io.write and io.stderr go there too, bytes as they are" do
    lua = taking(sandbox: Sandbox.files(%{}))

    assert capture_io(fn ->
             Lua.eval!(lua, ~S[io.write("a", 1) io.stderr:write("\255") io.output():write("b")])
           end) == ""

    assert taken() == ["a", "1", <<255>>, "b"]
  end

  test "writing to a file does not reach it" do
    lua = taking(sandbox: Sandbox.files(%{}))
    Lua.eval!(lua, ~S[io.output("/a.txt") io.write("in the file")])

    assert taken() == []
  end

  test "it stays with the state, through pcall and a second run" do
    {_, lua} = Lua.eval!(taking(), ~S[pcall(function() print("p") error("x") end)])
    Lua.eval!(lua, ~S[print("c")])

    assert taken() == ["p\n", "c\n"]
  end

  test "what the function raises is an error of the script" do
    lua = Lua.new(stdout: fn _data -> raise "closed" end)

    assert {[false, message], _lua} = Lua.eval!(lua, ~S[return pcall(print, "a")])
    assert message == "error in host function"
    assert_raise Lua.RuntimeException, ~r/closed/, fn -> Lua.eval!(lua, ~S[print("a")]) end
  end

  test "what the function raises brings no reference from another state" do
    lua = Lua.new(stdout: fn _data -> Lua.eval!(Lua.new(), "error({})") end, sandbox: Sandbox.files(%{}))

    for write <- [~S[print, "a"], ~S[io.write, "a"]] do
      assert {[false, message], _lua} = Lua.eval!(lua, "local t = {} return pcall(#{write})")
      assert is_binary(message)
    end
  end

  test "work done before the function raises stays done, and charged" do
    lua = Lua.new(stdout: fn _data -> raise "closed" end, sandbox: Sandbox.files(%{}))

    code = ~S"""
    local calls = 0
    local value = setmetatable({}, {__tostring = function() calls = calls + 1 return "v" end})
    pcall(print, value)
    return calls
    """

    assert {[1], _lua} = Lua.eval!(lua, code)

    bounded = Lua.new(stdout: fn _data -> raise "closed" end, max_instructions: 500, sandbox: Sandbox.files(%{}))

    for write <- ["print", "io.write"] do
      assert_raise Lua.RuntimeException, ~r/instruction budget/, fn ->
        Lua.eval!(bounded, "local s = string.rep('x', 1600) for i = 1, 20 do pcall(#{write}, s) end")
      end
    end
  end

  test "without one, print writes to stdout" do
    assert capture_io(fn -> Lua.eval!(Lua.new(stdout: nil), ~S[print("a")]) end) == "a\n"
  end

  test "anything but a function of one argument is refused" do
    for bad <- [:stdio, fn -> :ok end] do
      assert_raise ArgumentError, ~r/:stdout must be a function/, fn -> Lua.new(stdout: bad) end
    end
  end
end
