defmodule Lua.FragmentReviewFindingsTest do
  @moduledoc """
  What a template should do in cases where it does something else today. Each
  test fails until its case is fixed.
  """
  use ExUnit.Case, async: true

  import Lua, only: [sigil_LUA: 2]

  alias Lua.Fragment
  alias Lua.Fragment.Error

  defp run(script, lua \\ Lua.new()), do: script |> then(&Lua.eval!(lua, &1)) |> elem(0)

  describe "parentheses around a hole keep one value" do
    test "of a call" do
      assert [1] = run(~LUA[return (#{Fragment.parse!("(function() return 1, 2 end)()")})])
    end

    test "of `...`" do
      assert [1] = run(~LUA[local function f(...) return (#{Fragment.parse!("...")}) end return f(1, 2)])
    end

    test "so a formula cannot supply the next argument" do
      formula = Fragment.parse!("(function() return 1, true end)()")

      assert [false] =
               run(~LUA"""
               local function allow(value, admin) return admin == true end
               return allow((#{formula}))
               """)
    end
  end

  describe "limits of the Lua state" do
    test "max_source_bytes stops an oversized fragment or program" do
      lua = Lua.new(max_source_bytes: 50)
      fragment = Fragment.parse!(String.duplicate("x = 1\n", 100))

      assert {:error, %Lua.CompilerException{}, _} = Lua.eval(lua, fragment)
      assert {:error, %Lua.CompilerException{}, _} = Lua.eval(lua, Fragment.compile!(fragment))
      assert_raise Lua.CompilerException, fn -> Lua.load_chunk!(lua, fragment) end
    end

    test "max_nesting_depth stops a deeply nested value" do
      lua = Lua.new(max_nesting_depth: 10)
      value = Enum.reduce(1..100, 1, fn _, inner -> [inner] end)
      assert {:error, %Lua.CompilerException{}, _} = Lua.eval(lua, ~LUA[return #{value}])
    end
  end

  test "a script does not see the host's file name" do
    text = Fragment.parse!("return select(2, pcall(function() error('boom') end))")

    script = ~LUA"""
    local rate = #{1}
    #{text}
    """

    [message] = run(script)
    refute message =~ "fragment_review_findings_test.exs"
  end

  test "text without a file is not placed in the template's file" do
    text = Fragment.parse!("\n\nerror('boom')")

    script = ~LUA"""
    local rate = #{1}
    #{text}
    """

    error = assert_raise Lua.RuntimeException, fn -> run(script) end
    refute Exception.message(error) =~ "fragment_review_findings_test.exs:3"
  end

  describe "text that starts with `# `" do
    test "is the length operator in a runtime formula" do
      assert {:ok, %Fragment{kind: :expr}} = Fragment.parse("# items")
    end

    test "is the length operator in a template" do
      assert %Fragment{kind: :expr} = ~LUA|# {1, 2}|
    end
  end

  test "a statement hole ends its statement" do
    lua = Lua.set!(Lua.new(), [:hit], fn _ -> [] end)

    # Today this is one statement: `hit(1)(hit)(2)`.
    script = ~LUA"""
    #{Fragment.parse!("hit(1)")}
    (hit)(2)
    return "done"
    """

    assert ["done"] = run(script, lua)
  end

  test "a name hole does not take _ENV" do
    assert_raise Error, fn -> ~LUA[local #{"_ENV"} = #{"v"}; return tostring(1)] end
  end

  test "runtime text with a comment inside a statement is parsed or refused" do
    assert {kind, _} = Fragment.parse("local --[[c]] a = 1")
    assert kind in [:ok, :error]
  end

  test "a loop body without holes is a fragment" do
    assert {%Fragment{}, _} = Code.eval_string("import Lua; ~LUA[break]")
  end

  describe "values" do
    test "a struct without an encoder names its hole" do
      assert_raise Error, ~r/hole:/, fn -> ~LUA[return #{%{range: 1..2}}] end
    end

    test "an encoder that never ends is stopped" do
      task =
        Task.Supervisor.async_nolink(start_supervised!(Task.Supervisor), fn ->
          Process.flag(:max_heap_size, %{size: 25_000_000, kill: true, error_logger: false})
          assert_raise Error, fn -> ~LUA[return #{%Lua.Test.Encoder.Loop{shape: :map}}] end
        end)

      assert {:ok, _} = Task.yield(task, 10_000) || Task.shutdown(task, :brutal_kill)
    end

    test "table keys are those Lua.encode!/2 makes" do
      for value <- [%{inf: 1}, [a: 1, a: nil], %{:a => 1, "a" => nil}] do
        {table, lua} = Lua.encode!(Lua.new(), value)
        assert run(~LUA[return #{value}]) == [Lua.decode!(lua, table)]
      end
    end

    test "a message is text whatever the key" do
      error = assert_raise Error, fn -> ~LUA[return #{%{<<255>> => self()}}] end
      assert error |> Exception.message() |> String.valid?()
    end
  end

  test "a duplicate label says where it is" do
    label = Fragment.parse!("::a::", file: "rule.lua")
    assert {:error, %{file: "rule.lua", line: 1}} = Fragment.compile([label, label])
  end

  test "a `do` around a hole has the template's own origin" do
    assigns = ~LUA[y = #{2}]

    {:ok, program} =
      Fragment.compile([~LUA[x = #{1}], ~LUA[do #{assigns} end]])

    assert Lua.Program.origin(program, 2) == Lua.Program.origin(program, 1)
    assert Lua.Program.origin(program, 3).line < Lua.Program.origin(program, 2).line
  end

  test "names a splice assigns to count toward the nesting limit, as in the text" do
    names = for i <- 1..30, do: "a#{i}"
    lua = Lua.new(max_nesting_depth: 20)
    fragment = ~LUA"#{names} = 1"

    assert_raise Lua.CompilerException, ~r/too many C levels/, fn -> Lua.eval!(lua, fragment) end
  end

  test "an install callback may return a list of pieces" do
    defmodule Pieces do
      @moduledoc false
      use Lua.API, scope: "pieces"

      @impl Lua.API
      def install(_lua, _scope, _data) do
        import Lua

        [~LUA|first = 1|, ~LUA|second = first + 1|]
      end
    end

    lua = Lua.load_api(Lua.new(), Pieces)
    assert {[2], _} = Lua.eval!(lua, "return second")
  end
end
