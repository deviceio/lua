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

  test "bytes of text that is not ASCII reach a StringIO as they are" do
    {:ok, out} = StringIO.open("", encoding: :latin1)
    lua = Lua.new(stdout: &IO.binwrite(out, &1), sandbox: Sandbox.files(%{}))
    Lua.eval!(lua, ~S[print("café") io.write("\255")])

    assert StringIO.contents(out) == {"", "café\n" <> <<255>>}
  end

  test "each call is charged, however little it is given" do
    for write <- [~S[print("x")], ~S[io.write("x")]] do
      me = self()
      lua = Lua.new(stdout: &send(me, {:out, &1}), max_instructions: 10_000, sandbox: Sandbox.files(%{}))

      assert_raise Lua.RuntimeException, ~r/instruction budget/, fn ->
        Lua.eval!(lua, "while true do #{write} end")
      end

      assert length(taken()) in 100..625
    end
  end

  test "a call is charged for the bytes passed" do
    lua = taking(max_instructions: 100_000, sandbox: Sandbox.files(%{}))
    {_, _lua} = Lua.eval!(lua, ~S[local s = string.rep("x", 100000) for i = 1, 5 do io.write(s) end])

    assert_raise Lua.RuntimeException, ~r/instruction budget/, fn ->
      Lua.eval!(lua, ~S[local s = string.rep("x", 100000) for i = 1, 20 do io.write(s) end])
    end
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
    lua = Lua.new(stdout: fn _data -> raise Lua.VM.RuntimeError, value: {:tref, 0} end, sandbox: Sandbox.files(%{}))

    for write <- [~S[print, "a"], ~S[io.write, "a"]] do
      assert {[false, message], _lua} = Lua.eval!(lua, "return pcall(#{write})")
      assert message =~ "of another Lua state"
      refute message =~ "return {:error"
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
