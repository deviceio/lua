defmodule Lua.ProtectedCallBoundaryTest do
  @moduledoc """
  What `pcall` and `xpcall` stop, by what fails and where it fails.

  An exception is a Lua error to the script, however it was raised and whatever
  called the function that raised it: no host exception goes through a protected
  call. A `throw` and an `exit` are how a host function stops a script, so they do.
  """

  use ExUnit.Case, async: true

  defmodule BrokenMessage do
    @moduledoc false
    defexception [:state, :original, :value]

    @impl true
    def message(_), do: raise("broken message")
  end

  # Every kind of exception a host function can end with.
  @exceptions [
    "RuntimeError",
    "ArgumentError",
    "FunctionClauseError",
    "MatchError",
    "KeyError",
    "ArithmeticError",
    "an Erlang error",
    "a broken message/1",
    "a custom exception with odd fields"
  ]

  # Control flow of the host, which a script cannot catch.
  @non_local ["throw", "exit", "a call to a process that is gone", "a task that times out"]

  # Every way the VM and the standard library call into a function.
  @routes [
    {"a direct call", "boom()"},
    {"a for iterator", "for _ in boom do end"},
    {"ipairs over __index", "for _ in ipairs(setmetatable({}, {__index = boom})) do end"},
    {"__index", "local x = setmetatable({}, {__index = boom}).k"},
    {"__newindex", "setmetatable({}, {__newindex = boom}).k = 1"},
    {"__add", "local x = setmetatable({}, {__add = boom}) + 1"},
    {"__unm", "local x = -setmetatable({}, {__unm = boom})"},
    {"__concat", "local x = setmetatable({}, {__concat = boom}) .. 1"},
    {"__len", "local x = #setmetatable({}, {__len = boom})"},
    {"__eq", "local x = setmetatable({}, {__eq = boom}) == {}"},
    {"__lt", "local a = setmetatable({}, {__lt = boom}) local x = a < a"},
    {"__le", "local a = setmetatable({}, {__le = boom}) local x = a <= a"},
    {"__call", "setmetatable({}, {__call = boom})()"},
    {"__tostring through tostring", "tostring(setmetatable({}, {__tostring = boom}))"},
    {"__tostring through print", "print(setmetatable({}, {__tostring = boom}))"},
    {"a string.gsub callback", "string.gsub('a', 'a', boom)"},
    {"a string.gsub table", "string.gsub('a', 'a', setmetatable({}, {__index = boom}))"},
    {"a table.sort comparator", "table.sort({2, 1}, boom)"},
    {"__lt under table.sort", "local m = {__lt = boom} table.sort({setmetatable({}, m), setmetatable({}, m)})"},
    {"table.concat", "table.concat(setmetatable({}, {__index = boom, __len = function() return 1 end}))"},
    {"table.insert", "table.insert(setmetatable({}, {__len = boom}), 1)"},
    {"table.unpack", "table.unpack(setmetatable({}, {__index = boom}), 1, 2)"},
    {"table.move", "table.move(setmetatable({}, {__index = boom}), 1, 2, 3)"},
    {"a load reader", "assert(load(boom))"},
    {"the stdout function", "print('to the host')"},
    {"a host function calling back", "call_back(boom)"}
  ]

  @protected %{
    "pcall" => "return pcall(function() SRC end)",
    "xpcall" => "return xpcall(function() SRC end, function(e) return e end)"
  }

  defp fail!("RuntimeError"), do: raise("secret")
  defp fail!("ArgumentError"), do: raise(ArgumentError, "secret")
  defp fail!("FunctionClauseError"), do: Keyword.get(Process.get(:none, :not_a_list), :key)
  defp fail!("MatchError"), do: raise(MatchError, term: :secret)
  defp fail!("KeyError"), do: Map.fetch!(Process.get(:none, %{}), :secret)
  defp fail!("ArithmeticError"), do: 1 / Process.get(:none, 0)
  defp fail!("an Erlang error"), do: :erlang.error({:secret, 1})
  defp fail!("a broken message/1"), do: raise(BrokenMessage)
  defp fail!("a custom exception with odd fields"), do: raise(BrokenMessage, state: :x, original: :y, value: self())
  defp fail!("throw"), do: throw(:stopped)
  defp fail!("exit"), do: exit(:stopped)
  defp fail!("a call to a process that is gone"), do: GenServer.call(:no_such_process, :ping)

  defp fail!("a task that times out") do
    Task.await(Task.async(fn -> Process.sleep(:infinity) end), 0)
  end

  defp lua(kind, route) do
    stdout = fn _ -> if route == "the stdout function", do: fail!(kind) end

    # `load` is closed by default, and its reader is one of the routes.
    [stdout: stdout, sandbox: Lua.Sandbox.allow("load")]
    |> Lua.new()
    |> Lua.set!([:boom], fn _ -> fail!(kind) end)
    |> Lua.set!([:call_back], fn [function], state -> Lua.call_function!(state, function, []) end)
  end

  defp run(kind, route, source, protected) do
    Lua.eval!(lua(kind, route), String.replace(@protected[protected], "SRC", source))
  end

  for protected <- ["pcall", "xpcall"], {route, source} <- @routes do
    describe "#{protected}, #{route}" do
      for kind <- @exceptions do
        test "stops #{kind}" do
          {results, _} = run(unquote(kind), unquote(route), unquote(source), unquote(protected))

          assert [false, "error in host function"] = results
        end
      end

      for kind <- @non_local do
        test "lets #{kind} through to the host" do
          outcome =
            try do
              {:returned, run(unquote(kind), unquote(route), unquote(source), unquote(protected))}
            catch
              class, _reason -> class
            end

          assert outcome == unquote(if kind == "throw", do: :throw, else: :exit)
        end
      end
    end
  end

  describe "a Lua.RuntimeException from a host function" do
    for protected <- ["pcall", "xpcall"] do
      test "reaches #{protected} with its message" do
        lua = Lua.set!(Lua.new(), [:boom], fn _ -> raise Lua.RuntimeException, "told to the script" end)

        {[false, message], _} = Lua.eval!(lua, String.replace(@protected[unquote(protected)], "SRC", "boom()"))

        assert message =~ "told to the script"
      end
    end
  end

  # The VM raises on its own for a table that the state does not hold.
  describe "a reference to a table that is not in the state" do
    for source <- ["for _ in pairs(v) do end", "for _ in ipairs(v) do end", "next(v)", "local x = v.k"] do
      test "is an error to #{source}" do
        lua = Lua.set!(Lua.new(), [:foreign], fn _, state -> {[{:tref, 100_000}], state} end)

        {[false, message], _} =
          Lua.eval!(lua, "local v = foreign() return pcall(function() #{unquote(source)} end)")

        assert message =~ "not in this Lua state"
      end
    end
  end

  describe "without a protected call" do
    test "the host still gets the exception it raised, in the public exception" do
      lua = Lua.set!(Lua.new(), [:boom], fn _ -> raise ArgumentError, "secret" end)

      exception = assert_raise Lua.RuntimeException, fn -> Lua.eval!(lua, "boom()") end

      assert %ArgumentError{message: "secret"} = exception.original
      assert Exception.message(exception) =~ "secret"
    end

    test "the host gets its own throw and exit" do
      assert catch_throw(Lua.eval!(lua("throw", "none"), "boom()")) == :stopped
      assert catch_exit(Lua.eval!(lua("exit", "none"), "boom()")) == :stopped
    end
  end

  describe "a __tostring that does not return a string" do
    @bad "local v = setmetatable({}, {__tostring = function() return true end}) "

    test "is a Lua error to a script printing it" do
      {[false, message], _} = Lua.eval!(Lua.new(), @bad <> "return pcall(print, v)")

      assert message =~ "'__tostring' must return a string"
    end

    test "names the line for the host" do
      assert_raise Lua.RuntimeException, ~r/'__tostring' must return a string/, fn ->
        Lua.eval!(Lua.new(), @bad <> "print(v)")
      end
    end

    test "a number is printed" do
      test = self()
      lua = Lua.new(stdout: &send(test, {:printed, IO.iodata_to_binary(&1)}))

      Lua.eval!(lua, "print(setmetatable({}, {__tostring = function() return 42 end}))")

      assert_received {:printed, "42\n"}
    end
  end

  # A stop for a spent budget or a passed deadline is an error `pcall` returns,
  # and then every step after it stops again, so the script cannot go on.
  describe "a stop that a script cannot outlast" do
    @carries_on """
    pcall(function() while true do end end)
    xpcall(function() while true do end end, function() end)
    local n = 0
    while true do n = n + 1 end
    """

    test "max_instructions" do
      assert_raise Lua.RuntimeException, ~r/instruction budget/, fn ->
        Lua.eval!(Lua.new(max_instructions: 1_000), @carries_on)
      end
    end

    test "a deadline" do
      assert_raise Lua.RuntimeException, ~r/deadline/, fn ->
        Lua.new() |> Lua.set_deadline(20) |> Lua.eval!(@carries_on)
      end
    end
  end
end
