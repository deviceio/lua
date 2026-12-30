defmodule Lua.SandboxTest do
  use ExUnit.Case, async: true

  alias Lua.Sandbox
  alias Lua.VM.State
  alias Lua.VM.Table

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

  # Every function value anywhere in a state, also in tables that no global
  # leads to. A function a sandbox closed must not be among them.
  defp functions_in(lua) do
    for {_id, table} <- lua.state.tables, {_key, {:native_func, _} = function} <- table.data, uniq: true, do: function
  end

  # The functions the standard library installs, by the name a script uses.
  defp installed do
    state = Lua.new(sandboxed: []).state

    for name <- Sandbox.allowed(Sandbox.trusted()), into: %{} do
      value =
        case String.split(name, ".") do
          [name] -> State.get_global(state, name)
          [library, name] -> State.get_table(state, State.get_global(state, library)).data[name]
        end

      {name, value}
    end
  end

  # A state without the record of what its sandbox is.
  defp heap(lua), do: put_in(lua.state.cold.sandbox, nil)

  defp package?(lua), do: match?({:tref, _}, State.get_global(lua.state, "package"))

  defp all_names, do: Map.keys(Sandbox.default().functions)

  defp new(sandbox), do: Lua.new(sandbox: sandbox)

  defp eval(sandbox, code) do
    {results, _lua} = sandbox |> new() |> Lua.eval!(code)
    results
  end

  describe "the starting points" do
    test "default/0 is what Lua.new/0 does, entry for entry" do
      assert survey(new(Sandbox.default())) == survey(Lua.new())
      assert heap(new(Sandbox.default())) == heap(Lua.new())
      assert Sandbox.of(Lua.new()) == Sandbox.default()
    end

    test "trusted/0 is what an empty :sandboxed list does" do
      assert heap(new(Sandbox.trusted())) == heap(Lua.new(sandboxed: []))
      assert Sandbox.of(Lua.new(sandboxed: [])) == Sandbox.trusted()
    end

    test "every function the standard library installs is known, and none is made up" do
      {installed, []} = survey(Lua.new(sandboxed: []))

      # `unpack` is `table.unpack` under a second name.
      assert Sandbox.allowed(Sandbox.trusted()) == Enum.sort(installed -- ["unpack"])
    end

    test "every function the standard library holds in any table is known" do
      # Unlike the survey, this also finds one that no global leads to.
      assert MapSet.new(functions_in(Lua.new(sandboxed: []))) == MapSet.new(Map.values(installed()))
    end

    test "the default is a list of its own, and opens nothing a script could reach outside with" do
      closed = ~w(debug.getlocal debug.getmetatable debug.getupvalue debug.gethook debug.sethook debug.setlocal
          debug.setmetatable debug.setupvalue debug.upvalueid dofile load os.exit os.getenv os.tmpname require)

      assert Sandbox.allowed(Sandbox.trusted()) -- Sandbox.allowed(Sandbox.default()) == Enum.sort(closed)
      assert length(Sandbox.allowed(Sandbox.default())) == 79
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

  describe "a sandbox opens what it was asked to and nothing else" do
    # What each call may add to the sandbox it starts from.
    for {call, opened} <- [
          {quote(do: Sandbox.allow("os.getenv")), ["os.getenv"]},
          {quote(do: Sandbox.allow("require")), ["require"]},
          {quote(do: Sandbox.allow("load")), ["load"]},
          {quote(do: Sandbox.allow(:debug)),
           ~w(debug.gethook debug.getlocal debug.getmetatable debug.getupvalue debug.sethook debug.setlocal
              debug.setmetatable debug.setupvalue debug.upvalueid)},
          {quote(do: Sandbox.allow(:os)), ~w(os.exit os.getenv os.tmpname)},
          {quote(do: Sandbox.require_from("priv/lua")), ["require"]},
          {quote(do: Sandbox.block("os.time")), []},
          {quote(do: Sandbox.remove(:string)), []}
        ] do
      test "#{Macro.to_string(call)}" do
        sandbox = unquote(call)
        assert Sandbox.allowed(sandbox) -- Sandbox.allowed(Sandbox.default()) == unquote(opened)
      end
    end

    test "only/1, for each set and each function alone" do
      for {set, names} <- Sandbox.sets(), set not in [:io, :lfs] do
        assert Sandbox.allowed(Sandbox.only(set)) == Sandbox.allowed(Sandbox.trusted()) -- (all_names() -- names)
      end

      for name <- Sandbox.allowed(Sandbox.trusted()), do: assert(Sandbox.allowed(Sandbox.only(name)) == [name])
    end

    test "whatever allow/2 accepts is allowed afterwards" do
      for names <- [:os, :debug, :base, "unpack", "package", ["os.time", [:math]]] do
        assert names |> Sandbox.only() |> Sandbox.allowed?(names)
      end

      assert Sandbox.allowed?(Sandbox.trusted(), :os)
      refute Sandbox.allowed?(Sandbox.trusted(), :io)
      refute Sandbox.allowed?(Sandbox.trusted(), ["os.time", "os.execute"])
    end

    test "a closed function is nowhere in the state, so no script can get it back" do
      installed = installed()

      sandboxes =
        for name <- Map.keys(installed), change <- [&Sandbox.block/2, &Sandbox.remove/2] do
          change.(Sandbox.trusted(), name)
        end

      sets = for {set, _} <- Sandbox.sets(), set not in [:io, :lfs], do: Sandbox.only(set)

      for sandbox <- [Sandbox.default(), Sandbox.none(), Sandbox.allow("require")] ++ sets ++ sandboxes do
        present = sandbox |> new() |> functions_in() |> MapSet.new()

        found = for {name, function} <- installed, MapSet.member?(present, function), do: name
        assert Enum.sort(found) == Sandbox.allowed(sandbox)
      end
    end
  end

  describe "a script cannot undo it" do
    # `require` and `debug` are open here, which gives a script the most to try.
    @attempts """
    local found = {}
    local function try(how, f)
      local ok, value = pcall(f)
      if ok and type(value) == "function" then found[#found + 1] = how end
    end
    local string_table = getmetatable("").__index

    try("global", function() return os.getenv end)
    try("_G", function() return _G.os.getenv end)
    try("rawget", function() return rawget(os, "getenv") end)
    try("_G._G", function() return _G._G["os"]["getenv"] end)
    try("load", function() return load("return os.getenv")() end)
    try("load with an environment", function() return load("return getenv", "x", "t", os)() end)
    try("package.loaded", function() return package.loaded.os.getenv end)
    try("package.loaded._G", function() return package.loaded._G.os.getenv end)
    try("require", function() return require("os").getenv end)
    try("clearing package.loaded", function()
      package.loaded.os = nil
      return require("os").getenv
    end)
    try("metatable of os", function() return getmetatable(os).__index.getenv end)
    try("debug.getmetatable", function() return debug.getmetatable(os).__index.getenv end)
    try("a metatable on os", function()
      setmetatable(os, {__index = function(_, key) return package.loaded[key] end})
      return os.getenv
    end)
    try("clearing the global", function()
      os = nil
      return os.getenv
    end)
    try("the string methods", function() return ("x").rep end)
    try("the string metatable", function() return string_table.rep end)
    try("debug.getmetatable of a string", function() return debug.getmetatable("").__index.rep end)
    return table.concat(found, ", ")
    """

    test "for a removed function" do
      sandbox = Sandbox.remove(Sandbox.trusted(), ["os.getenv", "string.rep"])
      assert [""] = eval(sandbox, @attempts)
    end

    test "for a removed library" do
      sandbox = Sandbox.remove(Sandbox.trusted(), [:os, "string.rep"])
      assert [""] = eval(sandbox, @attempts)
      assert [nil] = eval(sandbox, ~S[return (next(require("os")))])
    end

    test "for a blocked function, which stays the one that raises" do
      for path <- [
            "os.getenv",
            "_G.os.getenv",
            ~S|require("os").getenv|,
            ~S|package.loaded.os.getenv|,
            ~S|load("return os.getenv")()|
          ] do
        assert_raise Lua.RuntimeException, ~r/os.getenv\(_\) is sandboxed/, fn ->
          eval(Sandbox.block(Sandbox.trusted(), "os.getenv"), ~s|return #{path}("HOME")|)
        end
      end
    end

    test "and what one script overwrites, the next state still has" do
      sandbox = Sandbox.remove("os.exit")
      assert ["mine"] = eval(sandbox, ~S|os.exit = function() return "mine" end return os.exit()|)
      assert [nil] = eval(sandbox, "return os.exit")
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

    test "a name cannot leave the directory, and a script cannot add one", %{tmp_dir: dir} do
      File.write!(Path.join(dir, "secret.lua"), ~s|return "secret"|)
      inside = Path.join(dir, "sub")
      absolute = dir |> Path.join("secret") |> Path.absname()

      names = [
        "../secret",
        "..secret",
        "...secret",
        ".secret",
        "secret.",
        "",
        "..",
        "sub..secret",
        "..\\secret",
        "/secret",
        "../secret.lua\0",
        "secret\0",
        absolute,
        String.replace(absolute, "/", ".")
      ]

      for name <- ["secret" | names] do
        lua = Lua.set!(new(Sandbox.require_from(inside)), [:name], name)

        assert {[false, "none"], _lua} =
                 Lua.eval!(lua, """
                 package.path = "#{dir}/?.lua;?.lua;?"
                 package.cpath = package.path
                 local ok, result = pcall(require, name)
                 if result == "secret" then return ok, result end
                 package = {loaded = {}, preload = {}, path = "#{dir}/?.lua"}
                 ok, result = pcall(require, name)
                 return ok, result == "secret" and result or "none"
                 """)
      end
    end

    test "a directory that would be read as several patterns is refused", %{tmp_dir: dir} do
      for path <- [dir <> ";" <> dir, "a;?.lua", "a\0b", "", nil, :priv, ~c"priv", 1] do
        assert_raise ArgumentError, ~r/require_from/, fn -> Sandbox.require_from([path]) end
      end

      assert_raise ArgumentError, ~r/at least one directory/, fn -> Sandbox.require_from([]) end
    end

    test "a later call replaces the directories", %{tmp_dir: dir} do
      sandbox = dir |> Sandbox.require_from() |> Sandbox.require_from(Path.join(dir, "sub"))
      assert ["inner"] = eval(sandbox, ~S[return require("inner")])
      assert [false] = eval(sandbox, ~S[return (pcall(require, "greet"))])
    end

    test "modules run in the same sandbox", %{tmp_dir: dir} do
      File.write!(Path.join(dir, "env.lua"), ~s|return (pcall(os.getenv, "HOME"))|)
      assert [false] = eval(Sandbox.require_from(dir), ~S[return require("env")])
    end

    test "blocking it again forgets the directory", %{tmp_dir: dir} do
      assert dir |> Sandbox.require_from() |> Sandbox.block("require") == Sandbox.default()
    end

    test "allowing the name alone works with Lua.set_lua_paths/2", %{tmp_dir: dir} do
      lua = "require" |> Sandbox.allow() |> new() |> Lua.set_lua_paths(Path.join(dir, "?.lua"))
      assert {["hello"], _lua} = Lua.eval!(lua, ~S[return require("greet")])
    end
  end

  describe "every function that takes names raises for" do
    for {label, call} <- [
          only: quote(do: &Sandbox.only/1),
          allow: quote(do: &Sandbox.allow/1),
          block: quote(do: &Sandbox.block/1),
          remove: quote(do: &Sandbox.remove/1),
          allowed?: quote(do: &Sandbox.allowed?(Sandbox.default(), &1))
        ] do
      test "#{label}" do
        call = unquote(call)

        for {names, message} <- [
              {"os.gettenv", ~s|Did you mean "os.getenv"?|},
              {:strng, "Did you mean :string?"},
              {["os.time", [:maths]], "Did you mean :math?"},
              {"string", "Did you mean :string?"},
              {:print, ~s|Did you mean "print"?|},
              {"", "The sets are"},
              {nil, "The sets are"},
              # Real Lua has these, and this library has nothing under the name.
              {"string.dump", "no function named"},
              {"coroutine.create", "no function named"},
              {"math.pi", "no function named"},
              {"_G", "no function named"},
              {42, "expected a function such as"},
              {%{}, "expected a function such as"},
              {{:os, :time}, "expected a function such as"},
              {~c"os.time", "expected a function such as"}
            ] do
          assert Exception.message(assert_raise(ArgumentError, fn -> call.(names) end)) =~ message
        end
      end
    end

    test "something else in the place of the sandbox" do
      # The wrong argument is the point. `apply/3` with a name from the list keeps
      # its type from the compiler, which would otherwise warn about these calls.
      for {name, args} <- [
            allow: ["os.time", "os.date"],
            block: ["os.time", "os.date"],
            remove: ["os.time", "os.date"],
            require_from: ["priv/a", "priv/b"],
            allowed?: ["os.time", "os.date"],
            allowed: [Lua.new()],
            blocked: [nil],
            removed: [[]]
          ] do
        assert_raise ArgumentError, ~r/expected a Lua.Sandbox as the first argument/, fn ->
          apply(Sandbox, name, args)
        end
      end

      assert_raise ArgumentError, ~r/expected a Lua state/, fn -> Sandbox.of(Sandbox.default()) end
    end
  end

  describe "a mistake raises" do
    for {names, message} <- [
          {"os.gettenv", ~s|no function named "os.gettenv" in the Lua standard library. Did you mean "os.getenv"?|},
          {:getenv, ~s|no set named :getenv in the Lua standard library. Did you mean "os.getenv"?|},
          {"debug", ~s|no function named "debug" in the Lua standard library. Did you mean :debug?|},
          {:strings, ~s|no set named :strings in the Lua standard library. Did you mean :string?|},
          {[[:package], [:require]], ~s|no set named :package in the Lua standard library. Did you mean "require"?|},
          {"io.open", ~r/cannot allow "io.open": it works on the files of a script.*Lua.Sandbox.files/},
          {:io, ~r/cannot allow :io: it works on the files of a script.*Lua.Sandbox.files/},
          {"io.popen", ~r/cannot allow "io.popen": this library does not implement it/},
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

  describe ":exclude" do
    test "puts the library's own function back, as allowing it does" do
      assert heap(Lua.new(exclude: [[:os, :getenv]])) == heap(new(Sandbox.allow("os.getenv")))
    end

    test "leaves a path nothing is at without a stub" do
      {[popen, stdin], _} =
        Lua.eval!(Lua.new(exclude: [[:io, :popen], [:io, :write]]), "return io.popen, type(io.stdin)")

      assert popen == nil
      assert stdin == "function"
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

  describe "of/1 inside a host function" do
    setup do
      test = self()
      report = fn _args, lua -> {[send(test, Sandbox.of(lua)) && true], lua} end
      %{report: report}
    end

    test "gives the sandbox of the running state", %{report: report} do
      sandbox = Sandbox.only([:base, "os.time"])
      sandbox |> new() |> Lua.set!([:report], report) |> Lua.eval!("return report()")
      assert_received ^sandbox
    end

    test "keeps what a host function blocks, also when it raises next", %{report: report} do
      lock = fn _args, lua -> {[], Lua.sandbox(lua, [:os, :time])} end
      lock_and_fail = fn _args, lua -> {:error, "no", Lua.sandbox(lua, [:os, :date])} end

      {_, lua} =
        Lua.new()
        |> Lua.set!([:report], report)
        |> Lua.set!([:lock], lock)
        |> Lua.set!([:lock_and_fail], lock_and_fail)
        |> Lua.eval!("lock() pcall(lock_and_fail) report()")

      blocked = Sandbox.block(["os.time", "os.date"])
      assert_received ^blocked
      assert Sandbox.of(lua) == blocked
      assert {_open, functions} = survey(lua)
      assert "os.time" in functions and "os.date" in functions
    end
  end

  test "of/1 counts a library as open while there is a second way to it" do
    for {lua, way} <- [
          {Lua.sandbox(Lua.new(), [:string]), ~S|("x"):rep(2)|},
          {Lua.sandbox(new(Sandbox.allow("require")), [:os]), ~S|require("os").time()|}
        ] do
      assert {[_value], _lua} = Lua.eval!(lua, "return #{way}")
    end

    assert Lua.new() |> Lua.sandbox([:string]) |> Sandbox.of() == Sandbox.default()
    # The file functions of `os` were blocked already, and the host has now named them too.
    named = "require" |> Sandbox.allow() |> Sandbox.block(["os.remove", "os.rename", "os.tmpname"])
    assert "require" |> Sandbox.allow() |> new() |> Lua.sandbox([:os]) |> Sandbox.of() == named
    assert Lua.new() |> Lua.sandbox([:os]) |> Sandbox.of() == Sandbox.block(:os)
  end

  test "of/1 agrees with what a script can call, whatever Lua.sandbox/2 blocked" do
    installed = installed()

    # Tries each function through every name and table a script can start from.
    reach = """
    local tables = {{os = os, table = table, string = string}, package and package.loaded, {string = getmetatable("").__index}}
    local found = {}
    for _, t in pairs(tables) do
      if type(t) == "table" then
        for _, name in ipairs({"os", "table", "string", "_G"}) do
          if type(t[name]) == "table" then found[#found + 1] = t[name] end
        end
      end
    end
    return found
    """

    for started <- [Sandbox.default(), Sandbox.allow("require")],
        paths <- [
          [[:os]],
          [[:os], [:require]],
          [[:os], [:package]],
          [[:os], [:require], [:package]],
          [[:table]],
          [[:table], [:package], [:unpack]],
          [[:unpack]],
          [[:table, :unpack]],
          [[:unpack], [:table, :unpack]],
          [[:string], [:package]],
          [["string", "rep"], [:string]],
          [["_G", "os", "time"]],
          [["_G", "_G", :os]],
          [["_ENV", "os", "time"], [:_ENV, :table]],
          [["_G", "string", "rep"], [:_G]],
          [["package", "loaded", "os"], [:os]],
          [[:os], ["package", "loaded", "os"]],
          [["package", "loaded"], [:table]],
          [["package", "loaded", "package"], [:package]],
          [["package", "loaded", "os", "time"], ["package", "loaded", "package", "loaded", "os", "clock"]],
          [["package", "loaded", "_G", "os", "time"]],
          [["package", "loaded", "os"]],
          [["os.time"], ["table.concat"]]
        ],
        # Without `require` there is no `package` table to block a path in.
        Sandbox.allowed?(started, "require") or not Enum.any?(paths, &match?(["package" | _], &1)) do
      lua = Enum.reduce(paths, new(started), &Lua.sandbox(&2, &1))
      script = if package?(lua), do: reach, else: String.replace(reach, "package.loaded", "nil")
      {[found], after_eval} = Lua.eval!(lua, script, decode: false)
      tables = after_eval.state |> State.get_table(found.ref) |> Table.to_map() |> Map.values()
      assert [_ | _] = tables

      reachable =
        for {:tref, _} = table <- [State.g_ref(lua.state) | tables],
            {_key, value} <- State.get_table(lua.state, table).data,
            into: MapSet.new(),
            do: value

      for name <- Sandbox.allowed(started), name =~ ~r/^(os|table|string)\./ do
        assert Sandbox.allowed?(Sandbox.of(lua), name) == MapSet.member?(reachable, installed[name]),
               "#{name} after blocking #{inspect(paths)}"
      end

      {[works?], _lua} = Lua.eval!(lua, ~S|return (pcall(require, "math"))|)
      assert Sandbox.allowed?(Sandbox.of(lua), "require") == works?, "require after blocking #{inspect(paths)}"
    end
  end

  test "of/1 passes over a path that led through a table of the host" do
    lua = Lua.new() |> Lua.sandbox([:os]) |> Lua.set!([:os], []) |> Lua.sandbox([:os, :mine]) |> Lua.sandbox([:mine, :f])
    assert Sandbox.of(lua) == Sandbox.block(:os)
  end

  test "of/1 reports the patterns require uses now" do
    lua = new(Sandbox.require_from("initial"))
    assert Sandbox.of(lua).require_paths == ["initial/?.lua"]
    assert Sandbox.of(Lua.set_lua_paths(lua, ["a/?.lua", "b/?.lua"])).require_paths == ["a/?.lua", "b/?.lua"]
    assert Sandbox.of(Lua.sandbox(lua, [:require])).require_paths == []

    old = Lua.set_lua_paths(Lua.new(exclude: [[:require], [:package]]), "c/?.lua")
    assert Sandbox.of(old).require_paths == ["c/?.lua"]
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

  describe "the limits on functions a callback wraps" do
    @tight [max_function_terms: 1, max_shared_function_words: 1]

    test "never refuse what a sandbox installs" do
      sandboxes = [
        Sandbox.default(),
        Sandbox.none(),
        Sandbox.block("string.rep"),
        Sandbox.block(Sandbox.trusted(), "os.exit"),
        Sandbox.only([:string]),
        Sandbox.require_from("priv/lua")
      ]

      for sandbox <- sandboxes do
        lua = Lua.new([sandbox: sandbox] ++ @tight)
        assert lua.state.instruction_count == 0
        assert Sandbox.of(lua) == sandbox

        blocked = Lua.sandbox(lua, [:my_function])
        assert_raise Lua.RuntimeException, ~r/my_function\(\) is sandboxed/, fn -> Lua.eval!(blocked, "my_function()") end
      end
    end

    test "charge a wrapping callback the same in every sandbox" do
      spent = fn opts ->
        lua =
          [max_instructions: 100_000]
          |> Keyword.merge(opts)
          |> Lua.new()
          |> Lua.set!([:wrap], fn [f], lua ->
            {wrapped, lua} = Lua.encode!(lua, fn _args -> [f] end)
            {[wrapped], lua}
          end)

        {_, lua} = Lua.eval!(lua, "local f = wrap for i = 1, 50 do f = wrap(f) end", decode: false)
        lua.state.instruction_count
      end

      expected = spent.([])
      assert expected > 0

      for sandbox <- [Sandbox.default(), Sandbox.trusted(), Sandbox.block("string.rep"), Sandbox.only([:base])] do
        assert spent.(sandbox: sandbox) == expected
      end
    end

    test "Sandbox.of/1 in a callback is not refused and spends nothing" do
      test = self()

      lua =
        [sandbox: Sandbox.block("string.rep"), max_instructions: 1_000]
        |> Keyword.merge(@tight)
        |> Lua.new()
        |> Lua.set!([:look], fn [], lua ->
          before = lua.state.instruction_count
          send(test, {Sandbox.of(lua), lua.state.instruction_count - before})
          {[], lua}
        end)

      Lua.eval!(lua, "look()")
      expected = Sandbox.block("string.rep")
      assert_received {^expected, 0}
    end
  end
end
