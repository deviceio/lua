defmodule Lua.SandboxTest do
  use ExUnit.Case, async: true

  alias Lua.Sandbox

  doctest Sandbox

  # Every function a script can reach through a global or a library table, with
  # whether calling it raises "is sandboxed".
  @survey """
  local names = {}
  for key, value in pairs(_G) do
    if type(value) == "table" and key ~= "_G" and key ~= "_ENV" then
      for name, member in pairs(value) do
        if type(member) == "function" then names[key .. "." .. name] = member end
      end
    elseif type(value) == "function" then
      names[key] = value
    end
  end
  local open, blocked = {}, {}
  for name, f in pairs(names) do
    local ok, message = true, ""
    -- `error` and `print` are called for no other effect.
    if name ~= "print" then ok, message = pcall(f) end
    if not ok and tostring(message):find("is sandboxed", 1, true) then
      blocked[#blocked + 1] = name
    else
      open[#open + 1] = name
    end
  end
  table.sort(open)
  table.sort(blocked)
  return open, blocked
  """

  defp survey(lua) do
    {[open, blocked], _lua} = Lua.eval!(lua, @survey)
    {values(open), values(blocked)}
  end

  defp values(list), do: Enum.map(list, &elem(&1, 1))

  defp new(sandbox), do: Lua.new(sandbox: sandbox)

  defp eval(sandbox, code) do
    {results, _lua} = sandbox |> new() |> Lua.eval!(code)
    results
  end

  describe "the starting points" do
    test "default/0 is what Lua.new/0 does, entry for entry" do
      assert survey(new(Sandbox.default())) == survey(Lua.new())
      assert new(Sandbox.default()).state == Lua.new().state
      assert Sandbox.of(Lua.new()) == Sandbox.default()
    end

    test "trusted/0 is what an empty :sandboxed list does" do
      assert new(Sandbox.trusted()).state == Lua.new(sandboxed: []).state
      assert Sandbox.of(Lua.new(sandboxed: [])) == Sandbox.trusted()
    end

    test "every function the standard library installs is known, and none is made up" do
      {installed, []} = survey(Lua.new(sandboxed: []))

      # `unpack` is `table.unpack` under a second name.
      assert Sandbox.allowed(Sandbox.trusted()) == Enum.sort(installed -- ["unpack"])
    end

    test "a state reports what its scripts can do" do
      for sandbox <- [Sandbox.default(), Sandbox.trusted(), Sandbox.block(:debug), Sandbox.remove(:os)] do
        # A `package` table holds no function of its own.
        {open, blocked} = survey(new(sandbox))
        assert Sandbox.allowed(sandbox) == Enum.sort(open -- ["unpack"])
        assert Sandbox.blocked(sandbox) == Enum.sort(blocked -- ["package"])
      end
    end

    test "none/0 leaves nothing to call" do
      for name <- ["print", "pairs", "string.rep", "math.abs", "unpack"] do
        assert_raise Lua.RuntimeException, ~r/is sandboxed/, fn -> eval(Sandbox.none(), "#{name}('x')") end
      end
    end
  end

  describe "changes" do
    test "the last one wins" do
      assert "os.time" |> Sandbox.block() |> Sandbox.allow(:datetime) == Sandbox.default()
      refute :debug |> Sandbox.allow() |> Sandbox.block("debug.sethook") |> Sandbox.allowed?(:debug)
    end

    test "the same functions make equal sandboxes, however they were named" do
      assert Sandbox.allow(["os.getenv", ["load"]]) == "load" |> Sandbox.allow() |> Sandbox.allow("os.getenv")
    end

    test "a removed function is gone from the library table, and through a string value" do
      sandbox = Sandbox.remove("string.rep")
      assert eval(sandbox, ~S[return string.rep, ("x").rep]) == [nil, nil]
    end

    test "blocking also covers the method call" do
      assert_raise Lua.RuntimeException, ~r/string.rep\(_, _\) is sandboxed/, fn ->
        eval(Sandbox.block("string.rep"), ~S[return ("x"):rep(3)])
      end
    end

    test "a library with a function left keeps its table" do
      assert [nil, "table"] = eval(Sandbox.remove("os.exit"), "return os.exit, type(os)")
      assert [nil] = eval(Sandbox.remove(:os), "return os")
      assert ["function"] = :os |> Sandbox.remove() |> Sandbox.allow("os.time") |> eval("return type(os.time)")
    end

    test "table.unpack and unpack are one function" do
      for name <- ["table.unpack", "unpack"] do
        assert [nil, nil] = eval(Sandbox.remove(name), "return unpack, table.unpack")
        assert_raise Lua.RuntimeException, ~r/is sandboxed/, fn -> eval(Sandbox.block(name), "unpack({})") end
      end
    end
  end

  describe "require" do
    @describetag :tmp_dir

    setup %{tmp_dir: dir} do
      File.mkdir_p!(Path.join(dir, "sub"))
      File.write!(Path.join(dir, "greet.lua"), ~s|return "hello"|)
      File.write!(Path.join(dir, "sub/inner.lua"), ~s|return "inner"|)
      :ok
    end

    test "reads modules from the directory", %{tmp_dir: dir} do
      assert ["hello", "inner"] = eval(Sandbox.require_from(dir), ~S[return require("greet"), require("sub.inner")])
      assert ["hello"] = eval(Sandbox.require_from(Path.join(dir, "?.lua")), ~S[return require("greet")])
    end

    test "opens nothing else", %{tmp_dir: dir} do
      assert Sandbox.allowed(Sandbox.require_from(dir)) -- Sandbox.allowed(Sandbox.default()) == ["require"]
    end

    test "blocking it again forgets the directory", %{tmp_dir: dir} do
      assert dir |> Sandbox.require_from() |> Sandbox.block("require") == Sandbox.default()
    end

    test "allowing the name alone works with Lua.set_lua_paths/2", %{tmp_dir: dir} do
      lua = "require" |> Sandbox.allow() |> new() |> Lua.set_lua_paths(Path.join(dir, "?.lua"))
      assert {["hello"], _lua} = Lua.eval!(lua, ~S[return require("greet")])
    end
  end

  describe "a mistake raises" do
    for {names, message} <- [
          {"os.gettenv", ~s|no function named "os.gettenv" in the Lua standard library. Did you mean "os.getenv"?|},
          {:getenv, ~s|no set named :getenv in the Lua standard library. Did you mean "os.getenv"?|},
          {"debug", ~s|no function named "debug" in the Lua standard library. Did you mean :debug?|},
          {:strings, ~s|no set named :strings in the Lua standard library. Did you mean :string?|},
          {[[:package], [:require]], ~s|no set named :package in the Lua standard library. Did you mean "require"?|},
          {"io.open", ~r/cannot allow "io.open": this library does not implement it/},
          {:io, ~r/cannot allow :io: this library does not implement it/},
          {42, ~r/expected a function such as/}
        ] do
      test "allow(#{inspect(names)})" do
        assert_raise ArgumentError, unquote(Macro.escape(message)), fn -> Sandbox.allow(unquote(names)) end
      end
    end

    test "for the old options next to the new one" do
      assert_raise ArgumentError, ~r/:sandbox cannot be combined/, fn ->
        Lua.new(sandbox: Sandbox.default(), exclude: [[:load]])
      end
    end

    test "for the old options even at their defaults" do
      assert_raise ArgumentError, ~r/cannot be combined/, fn -> Lua.new(sandbox: Sandbox.trusted(), exclude: []) end
    end

    test "for a path spelled the way Lua.sandbox/2 takes it, whatever the function" do
      for {library, names} <- Map.drop(Sandbox.sets(), [:base, :datetime]), name <- names do
        member = name |> String.split(".") |> List.last() |> String.to_atom()
        assert_raise ArgumentError, fn -> Sandbox.allow([[library, member]]) end
      end
    end

    test "for something that is not a sandbox" do
      assert_raise ArgumentError, ~r/must be a Lua.Sandbox/, fn -> Lua.new(sandbox: :trusted) end
    end
  end

  describe "of/1" do
    test "reads the old options too" do
      assert Sandbox.of(Lua.new(exclude: [[:os, :getenv]])) == Sandbox.allow("os.getenv")

      assert [sandboxed: [[:string, :rep]]] |> Lua.new() |> Sandbox.of() ==
               Sandbox.block(Sandbox.trusted(), "string.rep")
    end

    test "survives an evaluation and a change of globals" do
      {_, lua} = [sandbox: Sandbox.block("string.rep")] |> Lua.new() |> Lua.set!([:x], 1) |> Lua.eval!("y = x")
      assert Sandbox.of(lua) == Sandbox.block("string.rep")
    end

    test "follows Lua.sandbox/2, also for a function of the host" do
      lua = Lua.new() |> Lua.set!([:mine, :f], fn _ -> [1] end) |> Lua.sandbox([:mine, :f]) |> Lua.sandbox([:os, :time])
      assert Sandbox.of(lua) == Sandbox.block("os.time")
    end
  end

  test "a host API may use a blocked name" do
    lua = Lua.set!(new(Sandbox.remove(:os)), [:os, :getenv], fn [name] -> ["host #{name}"] end)
    assert {["host HOME", nil], _lua} = Lua.eval!(lua, ~S[return os.getenv("HOME"), os.time])
  end

  test "inspect shows the starting point and what differs" do
    assert inspect(Sandbox.default()) == "#Lua.Sandbox<default>"

    assert "os.getenv" |> Sandbox.allow() |> Sandbox.block("string.rep") |> inspect() ==
             ~s|#Lua.Sandbox<default, allow: ["os.getenv"], block: ["string.rep"]>|
  end
end
