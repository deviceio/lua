defmodule Lua.FragmentRuntimeTest do
  use ExUnit.Case, async: true

  import Lua, only: [sigil_LUA: 2]

  alias Lua.Fragment.Error

  describe "a filled program under a state's options" do
    test "prints through :stdout" do
      me = self()
      lua = Lua.new(stdout: &send(me, {:out, &1}))

      Lua.eval!(lua, ~LUA[print(#{"ready"})])

      assert_received {:out, "ready\n"}
    end

    test "reads and writes the state's files" do
      lua = Lua.new(sandbox: Lua.Sandbox.files(Lua.Sandbox.default(), %{}))

      write = ~LUA"""
      local file = assert(io.open(#{"notes.txt"}, "w"))
      file:write(#{"kept"})
      file:close()
      """

      {[], lua} = Lua.eval!(lua, write)

      assert {["kept"], _} = Lua.eval!(lua, ~LUA[return io.open(#{"notes.txt"}):read("a")])
    end

    test "keeps the sandbox" do
      template = ~LUA[return os.getenv(#{"HOME"})]

      assert_raise Lua.RuntimeException, ~r/os.getenv\(_\) is sandboxed/, fn -> Lua.eval!(Lua.new(), template) end
    end

    test "collects garbage" do
      lua = Lua.new(gc: :auto, gc_minor_after: 1)

      template = ~LUA"""
      local last
      for i = 1, #{500} do last = {#{"x"}} end
      return last[1]
      """

      assert {["x"], _} = Lua.eval!(lua, template)
    end

    test "stops at the instruction limit" do
      assert_raise Lua.RuntimeException, ~r/instruction budget/, fn ->
        Lua.eval!(Lua.new(max_instructions: 5), ~LUA"for i = 1, #{100} do end")
      end
    end

    test "measures its text against :max_source_bytes, however it is run" do
      lua = Lua.new(max_source_bytes: 50)
      text = String.duplicate("a", 100)
      fragment = ~LUA"return #{text}"
      program = Lua.Fragment.compile!(fragment)
      message = ~r/source exceeds max_source_bytes \(50 bytes\)/

      for script <- [fragment, program] do
        assert_raise Lua.CompilerException, message, fn -> Lua.eval!(lua, script) end
        assert_raise Lua.CompilerException, message, fn -> Lua.load_chunk!(lua, script) end
        assert {:error, error, _} = Lua.eval(lua, script)
        assert Exception.message(error) =~ message
      end

      assert {["a"], _} = Lua.eval!(lua, ~LUA[return #{"a"}])
    end

    test "refuses a value nested too deep to compile" do
      deep = Enum.reduce(1..200, 1, fn _, inner -> [inner] end)
      deeper = [deep]
      within = Enum.reduce(1..150, 1, fn _, inner -> [inner] end)

      assert {[_], _} = Lua.eval!(~LUA"return #{within}")

      # the same levels its text would take
      assert_raise Lua.CompilerException, ~r/too many C levels/, fn -> Lua.eval!(~LUA"return #{deep}") end

      error = assert_raise Error, fn -> ~LUA"return #{deeper}" end
      assert error.reason == "it is nested more than 200 tables deep"
      assert String.length(Exception.message(error)) < 500
    end

    test "keeps the comments of its templates in its text" do
      template = ~LUA"""
      --- Doubles a number.
      local function double(n) return n * #{2} end -- twice
      """

      text = Lua.Fragment.to_source(template)

      assert text =~ "--- Doubles a number."
      assert text =~ "-- twice"
    end

    test "names the template's file in an error from a function called later" do
      {_, lua} =
        Lua.eval!(~LUA"""
        function fail() error(#{"bad"}) end
        """)

      error = assert_raise Lua.RuntimeException, fn -> Lua.call_function!(lua, [:fail], []) end
      # no file of the host is in what a script can see
      assert Exception.message(error) =~ ~r/bad \(at template-[0-9a-f]{8}:1\)/
    end

    test "says what to do with a fragment given as a value" do
      assert_raise Lua.RuntimeException, ~r/it is a piece of program, not a value/, fn ->
        Lua.set!(Lua.new(), [:code], ~LUA"return #{1}")
      end
    end
  end

  describe "where an error from a hole points" do
    test "a heredoc: the Elixir line and column, with the hole underlined" do
      options = %{pid: self()}

      {error, line} =
        {assert_raise(Error, fn ->
           ~LUA"""
           local x = 1
           ask("é", #{options})
           """
         end), __ENV__.line - 2}

      assert {error.line, error.column} == {line, 21}
      assert error.file == Path.relative_to_cwd(__ENV__.file)

      assert Exception.message(error) =~
               String.trim_trailing("""
               #{String.pad_leading("#{line}", 4)} │ ask("é", \#{options})
                               ^^^^^^^^^^
               """)
    end

    test "a one-line sigil" do
      bad = self()
      {error, line} = {assert_raise(Error, fn -> ~LUA"return #{1}, #{bad}" end), __ENV__.line}

      written = __ENV__.file |> File.read!() |> String.split("\n") |> Enum.at(line - 1)
      {at, _} = :binary.match(written, "\#{bad}")

      assert {error.line, error.column} == {line, at + 1}
    end

    test "a later line of a sigil that is not a heredoc" do
      bad = self()

      error =
        assert_raise(Error, fn ->
          ~LUA[local x = 1
      return #{bad}]
        end)

      assert error.column == 14
    end

    test "after an escaped hole on the same line" do
      bad = self()

      error = assert_raise(Error, fn -> ~LUA"return \#{x}, #{bad}" end)

      assert {"return \\\#{x}, \#{bad}", 15, 6} = error.excerpt
    end

    test "a value assigned to" do
      one = 1
      error = assert_raise(Error, fn -> ~LUA"#{one} = 2" end)

      assert error.reason == "only a name, a field or an index can be assigned to"
      assert error.hole == "one"
      assert error.column
    end
  end
end

defmodule Lua.FragmentValueErrorsTest do
  @moduledoc "Values with no Lua source form raise the library's own error."
  use ExUnit.Case, async: true

  import Lua

  defmodule Secret do
    @moduledoc false
    defstruct [:token]
  end

  defp message(value) do
    Exception.message(assert_raise(Lua.Fragment.Error, fn -> ~LUA"return #{value}" end))
  end

  test "a struct without an encoder is named, and its fields are not shown" do
    message = message(%Secret{token: "hunter2"})

    assert message =~ "cannot put a %Lua.FragmentValueErrorsTest.Secret{} struct in a Lua template"
    assert message =~ "@derive {Lua.Encoder, only: [...]}"
    assert message =~ "hole:  \#{value}"
    refute message =~ "hunter2"
  end

  test "a value of a running state says so" do
    {[table], _} = Lua.eval!("return {}", decode: false)

    assert message(table) =~ "it belongs to a running Lua state"
  end

  test "a tuple says what to use" do
    assert message([{1, 2, 3}]) =~ "a tuple has no Lua form. Use a list, or a map"
  end
end
