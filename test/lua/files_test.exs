defmodule Lua.FilesTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Lua.FileError
  alias Lua.Files.Backend
  alias Lua.Sandbox
  alias Lua.TestFiles

  defp new(files \\ %{}, opts \\ [], lua_opts \\ []) do
    Lua.new([sandbox: Sandbox.files(files, opts)] ++ lua_opts)
  end

  defp mounts(table), do: Enum.reduce(table, VFS.new(), fn {at, fs}, vfs -> VFS.mount(vfs, at, fs) end)

  defp run(lua, script) do
    {results, lua} = Lua.eval!(lua, script)
    {results, lua}
  end

  defp results(files \\ %{}, script), do: files |> new() |> run(script) |> elem(0)

  defp contents(lua), do: lua |> Lua.files() |> TestFiles.contents()

  # Built once: `VFS.Memory.new/1` takes seconds for this many files.
  setup_all do
    %{full: VFS.Memory.new(for i <- 1..20_000, into: %{}, do: {"/dir/file#{i}", ""})}
  end

  defp operation do
    handle = member_of(~w(a b))

    one_of([
      tuple({constant(:write), handle, string(?A..?Z, min_length: 1, max_length: 3)}),
      tuple({constant(:seek), handle, member_of(~w(set cur end)), integer(-4..8)}),
      tuple({constant(:read), handle, integer(1..4)}),
      tuple({constant(:close), handle})
    ])
  end

  # Unbuffered files, as C keeps them: one content, and a place for each handle.
  # Returns the Lua lines to run, what they should find and the last content.
  defp model(modes, operations) do
    content = if Enum.any?(Map.values(modes), &(&1 in ~w(w w+))), do: "", else: "0123"

    handles =
      Map.new(modes, fn {name, mode} ->
        place = if mode == "a", do: byte_size(content), else: 0
        {name, %{mode: mode, place: place, open?: true}}
      end)

    {lines, found, _handles, content} =
      Enum.reduce(operations, {[], [], handles, content}, fn operation, {lines, found, handles, content} ->
        name = elem(operation, 1)

        case step(operation, handles[name], content) do
          :skip ->
            {lines, found, handles, content}

          {line, value, handle, content} ->
            found = if value == :none, do: found, else: [value | found]
            {[line | lines], found, %{handles | name => handle}, content}
        end
      end)

    {Enum.reverse(lines), Enum.reverse(found), content}
  end

  defp step(_operation, %{open?: false}, _content), do: :skip

  defp step({:close, name}, handle, content), do: {"#{name}:close()", :none, %{handle | open?: false}, content}

  defp step({:write, name, data}, handle, content) do
    at = if handle.mode in ~w(a a+), do: byte_size(content), else: handle.place
    stop = at + byte_size(data)
    padded = content <> :binary.copy(<<0>>, max(at - byte_size(content), 0))
    rest = binary_part(padded, min(stop, byte_size(padded)), max(byte_size(padded) - stop, 0))

    {~s|#{name}:write("#{data}")|, :none, %{handle | place: stop}, binary_part(padded, 0, at) <> data <> rest}
  end

  # Where an append handle is differs between C libraries, so it is not asked.
  defp step({:seek, _name, "cur", _offset}, %{mode: mode}, _content) when mode in ~w(a a+), do: :skip

  defp step({:seek, name, whence, offset}, handle, content) do
    from = %{"set" => 0, "cur" => handle.place, "end" => byte_size(content)}[whence]
    place = from + offset
    line = ~s|out[#out + 1] = tostring((#{name}:seek("#{whence}", #{offset})))|

    if place < 0,
      do: {line, "nil", handle, content},
      else: {line, "#{place}", %{handle | place: place}, content}
  end

  defp step({:read, _name, _count}, %{mode: mode}, _content) when mode in ~w(w a), do: :skip

  defp step({:read, name, count}, handle, content) do
    line = "out[#out + 1] = tostring(#{name}:read(#{count}))"

    if handle.place >= byte_size(content) do
      {line, "nil", handle, content}
    else
      taken = binary_part(content, handle.place, min(count, byte_size(content) - handle.place))
      {line, taken, %{handle | place: handle.place + byte_size(taken)}, content}
    end
  end

  # A path can only be blocked where each step to it is a table.
  defp has_loaded_io?(lua) do
    match?({[true], _}, Lua.eval!(lua, "return package.loaded.io ~= nil"))
  rescue
    Lua.RuntimeException -> false
  end

  describe "what a sandbox gets" do
    test "without files, io stays blocked" do
      assert_raise Lua.RuntimeException, ~r/sandboxed/, fn -> Lua.eval!(Lua.new(), ~S[io.open("a")]) end
      assert_raise ArgumentError, ~r/no file system/, fn -> Lua.files(Lua.new()) end
      assert_raise ArgumentError, ~r/no file system/, fn -> Lua.put_files(Lua.new(), VFS.Memory.new()) end
    end

    test "popen and os.execute stay blocked" do
      for script <- [~S[io.popen("ls")], ~S[os.execute("ls")]] do
        assert_raise Lua.RuntimeException, ~r/sandboxed/, fn -> Lua.eval!(new(), script) end
      end
    end

    test "a single function can be blocked" do
      sandbox = VFS.Memory.new() |> Sandbox.files() |> Sandbox.block("io.open")

      assert_raise Lua.RuntimeException, ~r/io.open.*sandboxed/, fn ->
        Lua.eval!(Lua.new(sandbox: sandbox), ~S[io.open("a")])
      end
    end

    test "a function the host took away stays away when the files are given after" do
      fs = VFS.Memory.new()

      for take <- [&Sandbox.block/2, &Sandbox.remove/2], names <- ["io.open", :io] do
        for sandbox <- [
              Sandbox.default() |> take.(names) |> Sandbox.files(fs),
              Sandbox.default() |> Sandbox.files(fs) |> take.(names),
              Sandbox.default() |> take.(names) |> Sandbox.files(fs) |> Sandbox.files(fs),
              Sandbox.trusted() |> take.(names) |> Sandbox.files(fs)
            ] do
          refute Sandbox.allowed?(sandbox, "io.open")

          assert_raise Lua.RuntimeException, ~r/sandboxed|nil/, fn ->
            Lua.eval!(Lua.new(sandbox: sandbox), ~S[io.open("a", "w")])
          end

          refute Sandbox.allowed?(Sandbox.of(Lua.new(sandbox: sandbox)), "io.open")

          assert [sandbox: sandbox] |> Lua.new() |> Sandbox.of() |> Sandbox.files(fs) |> Sandbox.allowed?("io.open") ==
                   false
        end
      end
    end

    test "a function the host takes away with Lua.sandbox/2 stays away when the files are given after" do
      starts = [
        fn -> Lua.new() end,
        fn -> Lua.new(exclude: [[:io, :open]]) end,
        fn -> Lua.new(sandboxed: []) end,
        fn -> Lua.new(sandbox: Sandbox.default()) end,
        fn -> Lua.new(sandbox: Sandbox.none()) end,
        fn -> Lua.new(sandbox: Sandbox.only(:base)) end,
        fn -> Lua.new(sandbox: Sandbox.trusted()) end
      ]

      paths = [[:io, :open], ["io", "open"], [:io], [:_G, :io, :open], [:package, :loaded, :io, :open]]

      states =
        for start <- starts, path <- paths, path != [:package, :loaded, :io, :open] or has_loaded_io?(start.()) do
          {path, Lua.sandbox(start.(), path)}
        end

      given = [{:sandboxed, Lua.new(sandboxed: [[:io, :open]])}, {:with_defaults, Lua.new(sandboxed: [[:io], [:os]])}]

      for {label, lua} <- states ++ given do
        sandbox = lua |> Sandbox.of() |> Sandbox.files(%{})

        refute Sandbox.allowed?(sandbox, "io.open"), inspect(label)

        assert_raise Lua.RuntimeException, ~r/sandboxed|nil/, fn ->
          Lua.eval!(Lua.new(sandbox: sandbox), ~S[io.open("a", "w")])
        end
      end
    end

    test "allow takes a block back, before the files are given or after" do
      fs = VFS.Memory.new()

      for sandbox <- [
            "io.open" |> Sandbox.block() |> Sandbox.files(fs) |> Sandbox.allow("io.open"),
            fs |> Sandbox.files() |> Sandbox.block("io.open") |> Sandbox.allow("io.open"),
            :os |> Sandbox.block() |> Sandbox.allow(:os) |> Sandbox.files(fs),
            :os |> Sandbox.remove() |> Sandbox.allow(:os) |> Sandbox.files(fs)
          ] do
        assert Sandbox.allowed?(sandbox, "io.open")
        assert Sandbox.allowed?(sandbox, "os.remove")
      end
    end

    test "what only the default or an empty sandbox closes, files opens" do
      for start <- [Sandbox.default(), Sandbox.none(), Sandbox.only(:base)] do
        assert start |> Sandbox.files(%{}) |> Sandbox.allowed?(["io.open", "os.remove"])
      end
    end

    test "a sandbox says what the host took away" do
      sandbox = Sandbox.block("io.open")

      assert inspect(sandbox) == ~s|#Lua.Sandbox<default, block: ["io.open"]>|
      refute sandbox == Sandbox.default()
      assert Sandbox.of(Lua.new(sandbox: sandbox)) == sandbox
      assert Sandbox.of(Lua.new()) == Sandbox.default()
    end

    test "Lua.sandbox/2 on a state with files is kept by its sandbox" do
      lua = Lua.sandbox(new(), [:io, :open])
      sandbox = lua |> Sandbox.of() |> Sandbox.files(%{})

      refute Sandbox.allowed?(sandbox, "io.open")
    end

    test "io.write and file:write take every number" do
      {_, lua} =
        run(new(), ~S[io.open("n", "w"):write(1/0, " ", -1/0, " ", 0/0, " ", 1.0, " ", 7):close()])

      assert contents(lua) == %{"/n" => "inf -inf nan 1.0 7"}

      parent = self()
      {_, _} = run(Lua.new(sandbox: Sandbox.files(%{}), stdout: &send(parent, &1)), ~S[io.write(1/0, 0/0)])
      assert_received "inf"
      assert_received "nan"
    end

    test "seek takes and gives Lua integers only" do
      open = ~S[local f = io.open("/a")] <> "\n"

      for offset <- ~w(2^70 -2^70 2^63 1/0 0/0 1.5 '1e30') do
        assert_raise Lua.RuntimeException, ~r/seek.*number has no integer representation/s, fn ->
          results(%{"/a" => "abc"}, open <> "return f:seek('set', #{offset})")
        end
      end

      assert_raise Lua.RuntimeException, ~r/number expected/, fn ->
        results(%{"/a" => "abc"}, open <> "return f:seek('set', {})")
      end

      max = 9_223_372_036_854_775_807
      assert results(%{"/a" => "abc"}, open <> "return f:seek('set', math.maxinteger)") == [max]

      for whence <- ~w(cur end) do
        assert [nil, "Invalid argument", 22] =
                 results(%{"/a" => "abc"}, open <> "f:read(1) return f:seek('#{whence}', math.maxinteger)")
      end

      assert [nil, "Invalid argument", 22] = results(%{"/a" => "abc"}, open <> "return f:seek('set', math.mininteger)")
    end

    test "the sandbox of a state rebuilds a state with the same files" do
      {_, lua} = run(new(), ~S[io.open("kept", "w"):write("yes"):close()])
      again = Lua.new(sandbox: Sandbox.of(lua))

      assert contents(again) == %{"/kept" => "yes"}
    end

    test "a directory of the host cannot be named by a string" do
      assert_raise ArgumentError, ~r/is a string, not a file system/, fn -> Sandbox.files("/etc") end
      assert_raise ArgumentError, ~r/is a string/, fn -> Lua.put_files(new(), "/etc") end
      assert_raise ArgumentError, ~r/expected a map of paths to contents/, fn -> Sandbox.files(:disk) end
    end

    test "unknown and invalid options are refused" do
      assert_raise ArgumentError, fn -> Sandbox.files(VFS.Memory.new(), max_bytes: 1) end
      assert_raise ArgumentError, ~r/non-negative integer/, fn -> Sandbox.files(VFS.Memory.new(), max_files: -1) end
    end

    test "nothing is read from or written to the host" do
      assert results(~S[return io.open("/etc/passwd")]) == [nil, "/etc/passwd: No such file or directory", 2]
    end
  end

  describe "reading" do
    setup do
      %{lua: new(%{"/f" => "one\ntwo\n3.5 0x10\nrest\nof it"})}
    end

    test "formats", %{lua: lua} do
      assert {["one", "two\n", 3.5, 16, "", "rest\nof it", "", nil], _lua} =
               run(lua, ~S[
                 local f = io.open("f")
                 local a, b, c, d, e = f:read("l", "L", "n", "n", "l")
                 return a, b, c, d, e, f:read("a"), f:read("a"), f:read()
               ])
    end

    test "counts", %{lua: lua} do
      assert {["on", "e", "", "\ntwo"], lua} =
               run(lua, ~S[f = io.open("f") return f:read(2), f:read(1), f:read(0), f:read(4)])

      assert {[nil], _lua} = run(lua, ~S[f:read("a") return f:read(0)])
    end

    test "lines", %{lua: lua} do
      assert {["one|two|3.5 0x10|rest|of it|"], _lua} =
               run(lua, ~S[local s = "" for line in io.lines("f") do s = s .. line .. "|" end return s])
    end

    test "lines longer than the reading window" do
      long = String.duplicate("x", 200_000)
      assert [^long, "y"] = results(%{"/f" => long <> "\ny"}, ~S[local f = io.open("f") return f:read("l", "l")])
    end

    test "seek" do
      assert [0, 2, "cd", 6, 4, "ef", 8, nil] =
               results(%{"/f" => "abcdef"}, ~S[
                 local f = io.open("f")
                 return f:seek(), f:seek("set", 2), f:read(2), f:seek("end"), f:seek("cur", -2), f:read("a"),
                   f:seek("set", 8), f:read(1)
               ])

      assert [nil, "Invalid argument", 22] = results(%{"/f" => ""}, ~S[return io.open("f"):seek("set", -1)])
    end

    test "misuse" do
      assert [false, message] = results(%{"/f" => ""}, ~S[return pcall(io.open("f").read, io.open("f"), "x")])
      assert message =~ "invalid format"

      assert [false, message] = results(~S[return pcall(io.open, "f", "rz")])
      assert message =~ "invalid mode"

      assert [nil, "Bad file descriptor", 9] = results(%{"/f" => ""}, ~S[return io.open("f"):write("x")])
      assert [nil, "Bad file descriptor", 9] = results(~S[return io.open("f", "w"):read()])
      assert [false, message] = results(~S[local f = io.open("f", "w") f:close() return pcall(f.write, f, "x")])
      assert message =~ "closed file"
    end

    test "io.lines of a file that is not there" do
      assert [false, message] = results(~S[return pcall(io.lines, "nope")])
      assert message =~ "cannot open file 'nope' (No such file or directory)"
    end
  end

  describe "writing" do
    test "w, a, r+, w+ and a+" do
      {["JEllo!", "xy", "seed+1"], lua} =
        run(new(%{"/log" => "seed"}), ~S[
          io.open("new", "w"):write("hel", "lo", "!"):close()
          local f = io.open("new", "r+") f:write("JE") f:close()

          local g = io.open("other", "w+") g:write("xy") g:seek("set")
          local other = g:read("a") g:close()

          local h = io.open("log", "a+") h:write("+1") h:seek("set")
          local log = h:read("a") h:close()

          return io.open("new"):read("a"), other, log
        ])

      assert contents(lua) == %{"/log" => "seed+1", "/new" => "JEllo!", "/other" => "xy"}
    end

    test "append goes to the end, also after a seek" do
      {_, lua} = run(new(%{"/f" => "ab"}), ~S[local f = io.open("f", "a") f:seek("set", 0) f:write("c") f:close()])
      assert contents(lua)["/f"] == "abc"
    end

    test "writing past the end fills with zero bytes" do
      {_, lua} = run(new(), ~S[local f = io.open("f", "w") f:write("a") f:seek("set", 3) f:write("b") f:close()])
      assert contents(lua)["/f"] == "a\0\0b"
    end

    test "directories are made" do
      {_, lua} = run(new(), ~S[io.open("/a/b/c.txt", "w"):write("deep"):close()])
      assert contents(lua) == %{"/a/b/c.txt" => "deep"}
    end

    test "what is not closed is saved when the evaluation ends" do
      {_, lua} = run(new(), ~S[f = io.open("f", "w") f:write("one")])
      assert contents(lua)["/f"] == "one"

      {_, lua} = run(lua, ~S[f:write(" two")])
      assert contents(lua)["/f"] == "one two"
    end

    test "a second handle sees what the first wrote" do
      assert ["abc"] = results(~S[local f = io.open("f", "w") f:write("abc") return io.open("f"):read("a")])
    end

    test "many small writes to a few files" do
      {_, lua} =
        run(new(), ~S[
          local a, b = io.open("a", "w"), io.open("b", "w+")
          for i = 1, 5000 do a:write("x") b:write("y") end
        ])

      assert contents(lua) == %{"/a" => String.duplicate("x", 5000), "/b" => String.duplicate("y", 5000)}
    end

    test "the standard files and the current ones" do
      {output, lua} =
        with_output(new(%{"/in" => "7\n"}), ~S[
          io.write("a", 1, "\n")
          io.stdout:write("b\n")
          io.stderr:write("c\n")
          io.output("out")
          io.write("to a file")
          io.input("in")
          local n = io.read("n")
          io.output():close()
          io.output(io.stdout)
          io.write(n, "\n")
          return io.type(io.stdout), io.type(io.open("in")), io.type(1), io.close(io.stdout)
        ])

      assert output == "a1\nb\nc\n7\n"
      assert contents(lua)["/out"] == "to a file"
    end

    test "tmpfile" do
      assert ["scratch"] = results(~S[local f = io.tmpfile() f:write("scratch") f:seek("set") return f:read("a")])
    end

    test "files print as files" do
      assert ["userdata", open, "file (closed)", "FILE*"] =
               results(~S[
                 local f = io.open("f", "w")
                 local t, open = type(f), tostring(f)
                 f:close()
                 return t, open, tostring(f), getmetatable(f).__name
               ])

      assert open =~ ~r/\Afile \(0x[0-9a-f]+\)\z/
    end

    test "other userdata has no methods" do
      lua = Lua.set!(new(), [:thing], {:userdata, :host})

      assert_raise Lua.RuntimeException, ~r/index a userdata/, fn -> Lua.eval!(lua, "thing:read()") end
      assert_raise Lua.RuntimeException, ~r/FILE\*/, fn -> Lua.eval!(lua, "io.close(thing)") end
    end
  end

  defp with_output(lua, script) do
    {result, output} = ExUnit.CaptureIO.with_io(fn -> run(lua, script) end)
    {output, elem(result, 1)}
  end

  describe "hostile paths" do
    test ".. stays inside the root" do
      {_, lua} = run(new(), ~S[io.open("../../../../etc/passwd", "w"):write("mine"):close()])
      assert contents(lua) == %{"/etc/passwd" => "mine"}
    end

    test "empty, NUL, not UTF-8, too long and too deep are refused" do
      for {path, number} <- [
            {~S[""], 2},
            {~S["a\0b"], 22},
            {~S["a\255"], 22},
            {~S[string.rep("a", 2000)], 36},
            {~S[string.rep("a/", 40)], 36}
          ],
          mode <- ["r", "w"] do
        assert [nil, message, ^number] = results("return io.open(#{path}, '#{mode}')")
        assert byte_size(message) < 1_200
      end
    end

    test "a directory is not a file" do
      lua = new(%{"/d/f" => "x"})

      for mode <- ["r", "w", "a", "r+"] do
        assert {[nil, _message, 21], _lua} = run(lua, "return io.open('/d', '#{mode}')")
        assert {[nil, _message, 21], _lua} = run(lua, "return io.open('/', '#{mode}')")
      end
    end

    test "names that look like links or devices are only names" do
      {_, lua} = run(new(), ~S[io.open("~/.ssh/id -> /etc", "w"):close() io.open("CON:", "w"):close()])
      assert lua |> contents() |> Map.keys() |> Enum.sort() == ["/CON:", "/~/.ssh/id -> /etc"]
    end
  end

  describe "limits" do
    test "size of one file" do
      lua = new(%{}, max_file_bytes: 10)

      assert {[nil, "File too large", 27], lua} =
               run(lua, ~S[local f = io.open("f", "w") f:write("12345") return f:write("678901")])

      assert contents(lua)["/f"] == "12345"

      for script <- [
            ~S[local f = io.open("g", "w+") f:seek("set", 100) return f:write("x")],
            ~S[local f = io.open("g", "w") for i = 1, 100 do assert(f:write("x")) end],
            ~S[local f = io.open("g", "a") for i = 1, 100 do assert(f:write("x")) f:flush() end]
          ] do
        case Lua.eval(lua, script) do
          {:ok, [nil, "File too large", 27], _lua} -> :ok
          {:error, error, _lua} -> assert Exception.message(error) =~ "File too large"
        end
      end
    end

    test "bytes in all, across files and open handles" do
      lua = new(%{}, max_total_bytes: 10)

      assert {[true, nil, "No space left on device", 28], lua} =
               run(lua, ~S[
                 a, b = io.open("a", "w"), io.open("b", "w")
                 return a:write("123456") ~= nil, b:write("123456")
               ])

      assert contents(lua) == %{"/a" => "123456", "/b" => ""}
    end

    test "what the host put there does not count, and shrinking gives room back" do
      lua = new(%{"/big" => String.duplicate("x", 100)}, max_total_bytes: 10)

      {[true], _lua} =
        run(lua, ~S[
          io.open("big", "w"):close()
          io.open("a", "w"):write("1234567890"):close()
          io.open("a", "w"):close()
          return io.open("b", "w"):write("1234567890"):close()
        ])
    end

    test "number of files" do
      assert [nil, "c: No space left on device", 28] =
               %{"/host" => ""}
               |> new(max_files: 2)
               |> run(~S[io.open("a", "w"):close() io.open("b", "w"):close() return io.open("c", "w")])
               |> elem(0)
               |> then(fn [nil, message, n] -> [nil, String.replace_prefix(message, "/", ""), n] end)
    end

    test "open files, and closed or forgotten ones give their place back" do
      lua = new(%{"/f" => ""}, [max_open: 3], gc: :auto)

      assert {[nil, "f: Too many open files (close the ones you are done with)", 24], _lua} =
               run(lua, ~S[a, b, c = io.open("f"), io.open("f"), io.open("f") return io.open("f")])

      assert {[], _lua} = run(lua, ~S[for i = 1, 20 do io.open("f"):close() end])
      assert {[], _lua} = run(lua, ~S[for i = 1, 20 do local f = assert(io.open("f")) collectgarbage() end])
    end

    test "a string read from a file is held to max_string_bytes" do
      lua = new(%{"/f" => String.duplicate("x", 100)}, [], max_string_bytes: 50)

      for format <- [~S["a"], ~S["l"], "80"] do
        assert_raise Lua.RuntimeException, ~r/string too large|length overflow/, fn ->
          Lua.eval!(lua, "return io.open('f'):read(#{format})")
        end
      end
    end
  end

  describe "a line as long as a string may be" do
    test "is read, when its newline is left out" do
      length = 65_536
      lua = new(%{}, [], max_string_bytes: length)

      script = """
      local f = io.open("/f", "w+")
      f:write(string.rep("x", #{length})) f:write("\\n") f:flush() f:seek("set", 0)
      return #f:read("l")
      """

      assert {[^length], _lua} = run(lua, script)

      assert_raise Lua.RuntimeException, ~r/string too large|length overflow/, fn ->
        Lua.eval!(lua, String.replace(script, ~S[read("l")], ~S[read("L")]))
      end
    end
  end

  describe "budgets" do
    test "file work is charged" do
      lua = new(%{}, [], max_instructions: 100_000)

      for script <- [
            ~S[while true do io.open("f", "w"):close() end],
            ~S[local f = io.open("f", "w") while true do f:write("x") end],
            ~S[local f = io.open("f", "w") while true do f:write("x") f:flush() end]
          ] do
        assert {:error, error, _lua} = Lua.eval(lua, script)
        assert Exception.message(error) =~ "instruction budget"
      end
    end

    test "a deadline stops file work" do
      lua = Lua.set_deadline(new(), 50)

      assert {:error, error, _lua} = Lua.eval(lua, ~S[while true do io.open("f", "w"):close() end])
      assert Exception.message(error) =~ "deadline"
    end

    # Finding out that a path is not there looks at every file, and the script
    # pays for that, so a budget bounds the time on a full file system too.
    test "a loop of file calls on a full file system ends about as soon as a plain loop", %{full: fs} do
      time = fn lua, script ->
        {microseconds, {:error, error, _lua}} = :timer.tc(fn -> Lua.eval(lua, script) end)
        assert Exception.message(error) =~ "instruction budget"
        microseconds
      end

      plain = time.(new(%{}, [], max_instructions: 1_000_000), ~S[while true do end])

      for script <- [~S[while true do io.open("missing") end], ~S[while true do io.open("new", "w"):close() end]] do
        assert time.(new(fs, [], max_instructions: 1_000_000), script) < 10 * plain + 100_000
      end
    end

    test "a deadline stops file work on a full file system", %{full: fs} do
      lua = Lua.set_deadline(new(fs), 100)

      {microseconds, {:error, error, _lua}} =
        :timer.tc(fn -> Lua.eval(lua, ~S[while true do io.open("missing") end]) end)

      assert Exception.message(error) =~ "deadline"
      assert microseconds < 1_000_000
    end

    test "work on paths, open files and long lines is paid for before it is done" do
      time = fn lua, script ->
        {microseconds, {:error, error, _lua}} = :timer.tc(fn -> Lua.eval(lua, script) end)
        assert Exception.message(error) =~ "instruction budget"
        microseconds
      end

      budget = [max_instructions: 1_000_000]
      plain = time.(new(%{}, [], budget), ~S[while true do end])

      many_open = ~S|local t = {} for i = 1, 250 do t[i] = io.open("f" .. i, "w") t[i]:write("x") end |

      loops = [
        {%{}, [], ~S|local p = ("a/"):rep(500) while true do io.open(p) end|},
        {%{}, [], ~S|local p = ("a"):rep(999) .. "\0" while true do io.open(p) end|},
        {%{}, [], ~S|local p = ("\255"):rep(1000) while true do io.open(p) end|},
        {%{}, [], ~S|local p = ("abcdefghijklmnopqrstuvwxyz01234/"):rep(30) while true do io.open(p .. "x", "w") end|},
        {%{}, [], many_open <> ~S|local f = t[1] while true do f:write("x") end|},
        {%{"/r" => "a"}, [], ~S|local f = io.open("r") while true do f:read(0) end|},
        {%{"/r" => "a"}, [], ~S|local f = io.open("r") while true do f:seek("set") f:read("n") end|},
        {%{}, [max_string_bytes: 1_000_000],
         ~S|local f = io.open("b", "w+") for i = 1, 16 do f:write(("a"):rep(1000000)) end
            f:seek("set") while true do pcall(f.read, f, "l") end|}
      ]

      for {files, lua_opts, script} <- loops do
        assert time.(new(files, [], budget ++ lua_opts), script) < 10 * plain + 100_000, script
      end
    end

    test "opening a file that is there does not pay for the other files", %{full: fs} do
      lua = new(fs, [], max_instructions: 1_000_000)

      {:error, _error, lua} =
        Lua.eval(lua, ~S[n = 0 while true do io.open("dir/file1"):close() n = n + 1 end])

      assert Lua.get!(lua, [:n]) > 1_000
    end

    test "writes made before the budget ran out are saved" do
      lua = new(%{}, [], max_instructions: 100_000)
      {:error, _error, lua} = Lua.eval(lua, ~S[io.open("f", "w"):write("before") while true do end])

      assert contents(lua)["/f"] == "before"
    end
  end

  describe "several files open on one path" do
    test "the string limit holds for what another file has just written" do
      lua = new(%{}, [], max_string_bytes: 50)

      assert {:error, error, _lua} =
               Lua.eval(lua, ~S[
                 local w = io.open("f", "w")
                 local r = io.open("f")
                 w:write(string.rep("a", 40)) w:write(string.rep("b", 40))
                 return r:read(80)
               ])

      assert Exception.message(error) =~ "string"
    end

    test "writing in the middle keeps what another file added" do
      assert ["abcXefgh"] =
               results(~S[
                 local w = io.open("f", "w")
                 w:write("abc") w:flush()
                 io.open("f", "a"):write("defgh"):close()
                 w:write("X") w:close()
                 return io.open("f"):read("a")
               ])
    end

    test "seek moves an append-only file, and writes still go to the end" do
      assert [2, 2, "abcdefg"] =
               results(%{"/f" => "abcdef"}, ~S[
                 local f = io.open("f", "a")
                 local a = f:seek("set", 2)
                 local b = f:seek()
                 f:write("g") f:close()
                 return a, b, io.open("f"):read("a")
               ])
    end
  end

  describe "as Lua does" do
    test "flush gives true" do
      assert [true, true] = results(~S[local f = io.open("f", "w") f:write("a") return f:flush(), io.flush()])
    end

    test "a number after many spaces is read" do
      assert [42] = results(%{"/f" => String.duplicate(" ", 500) <> "42"}, ~S[return io.open("f"):read("n")])
    end

    test "a bad argument keeps what the ones before it did" do
      assert [false, false, "abc", "two"] =
               results(%{"/in" => "one\ntwo\n"}, ~S[
                 local f = io.open("f", "w")
                 local wrote = pcall(f.write, f, "abc", {})
                 f:close()
                 local r = io.open("in")
                 local read = pcall(r.read, r, "l", "x")
                 return wrote, read, io.open("f"):read("a"), r:read("l")
               ])
    end

    test "a temporary file is gone once closed, and gives its place back" do
      lua = new(%{}, max_files: 1)

      {_, lua} =
        run(
          lua,
          ~S[for i = 1, 5 do local f = io.tmpfile() f:write("data") f:seek("set") assert(f:read("a") == "data") f:close() end]
        )

      assert contents(lua) == %{}
      {_, lua} = run(lua, ~S[io.open("kept", "w"):close()])
      assert contents(lua) == %{"/kept" => ""}
    end

    test "a forgotten temporary file is removed when its handle is collected" do
      lua = new(%{}, [max_open: 1], gc: :auto)
      {_, lua} = run(lua, ~S[io.tmpfile():write("x")])
      lua = Lua.gc(lua, mode: :major)

      assert contents(lua) == %{}
    end
  end

  describe "a file system that hands back more than it was asked for" do
    test "a read takes only what was asked for" do
      big = String.duplicate("x", 5_000_000)
      lua = new(%TestFiles{kind: :ignores_range, files: VFS.Memory.new(%{"/big" => big})})

      assert {["xxxxxxxxxx", 10], _lua} = run(lua, ~S[local s = io.open("big"):read(10) return s, #s])
    end

    test "a stream that never gives a byte ends" do
      lua = new(%TestFiles{kind: :empty_chunks, files: VFS.Memory.new(%{"/f" => "abc"})})

      assert {[nil], _lua} = run(lua, ~S[return io.open("f"):read(1)])
    end
  end

  describe "a file system that refuses a range past the end of a file" do
    for mode <- ["a", "a+", "r+"] do
      test "an empty file is written to in mode #{mode}" do
        lua = new(%TestFiles{kind: :strict_range, files: VFS.Memory.new(%{"/empty" => ""})})

        {[true], lua} =
          run(lua, "local f = assert(io.open('/empty', '#{unquote(mode)}')) f:write('x') return f:close()")

        assert Lua.files(lua).files |> VFS.read_file("/empty") |> elem(1) == "x"
      end
    end

    test "an empty file is read" do
      lua = new(%TestFiles{kind: :strict_range, files: VFS.Memory.new(%{"/empty" => ""})})

      assert {["", nil], _lua} = run(lua, ~S[return io.open("empty"):read("a"), io.open("empty"):read("l")])
    end
  end

  describe "the state is a value" do
    test "two copies of a state go their own ways" do
      {_, lua} = run(new(), ~S[f = io.open("f", "w") f:write("a")])
      {_, left} = run(lua, ~S[f:write("left")])
      {_, right} = run(lua, ~S[f:write("right")])

      assert contents(left)["/f"] == "aleft"
      assert contents(right)["/f"] == "aright"
      assert contents(lua)["/f"] == "a"
    end

    test "what a failed pcall wrote stays written, like any change to a table" do
      assert [false, "ab"] =
               results(~S[
                 local f = io.open("f", "w")
                 local ok = pcall(function() f:write("a") io.open("g", "w"):write("b") error("no") end)
                 f:close()
                 return ok, io.open("f"):read("a") .. io.open("g"):read("a")
               ])
    end

    test "after an error at top level the state keeps what was written" do
      {:error, _error, lua} = Lua.eval(new(), ~S[io.open("f", "w"):write("x") error("boom")])
      assert contents(lua)["/f"] == "x"
    end

    test "call_function saves" do
      {_, lua} = run(new(), ~S[function save(text) io.open("f", "a"):write(text) end])

      {:ok, _, lua} = Lua.call_function(lua, [:save], ["a"])
      {_, lua} = Lua.call_function!(lua, [:save], ["b"])

      assert contents(lua)["/f"] == "ab"
    end

    test "inside a host function the files can be read" do
      test = self()

      lua =
        Lua.set!(new(), [:peek], fn _args, state ->
          send(test, {:seen, TestFiles.contents(Lua.files(state))})
          {[], state}
        end)

      run(lua, ~S[local f = io.open("f", "w") f:write("so far") peek() f:write(", more")])

      assert_received {:seen, %{"/f" => "so far"}}
    end

    test "Lua.gc/2 keeps the standard files and saves dropped ones" do
      {_, lua} = run(new(), ~S[io.open("f", "w"):write("x") io.output("out")])
      lua = Lua.gc(lua)

      {_, lua} = run(lua, ~S[io.write("y") io.output():flush() return io.type(io.stdin)])
      assert contents(lua) == %{"/f" => "x", "/out" => "y"}
      assert map_size(lua.state.cold.files.handles) == 4
    end

    test "a file held only by an iterator survives collection" do
      assert ["abc"] =
               results(%{"/f" => "a\nb\nc\n"}, ~S[
                 local s = ""
                 for line in io.lines("f") do collectgarbage() s = s .. line end
                 return s
               ])
    end

    test "put_files starts over" do
      {_, lua} = run(new(%{}, max_files: 1), ~S[f = io.open("a", "w") f:write("x")])
      lua = Lua.put_files(lua, VFS.Memory.new(%{"/in" => "new"}))

      assert {["closed file", "new"], lua} = run(lua, ~S[return io.type(f), io.open("in"):read("a")])
      {_, lua} = run(lua, ~S[io.open("b", "w"):close()])
      assert contents(lua) == %{"/b" => "", "/in" => "new"}
    end
  end

  describe "a file system that raises, throws, exits or answers nonsense" do
    @kinds [:raising, :throwing, :exiting, :malformed]

    defp failing(kind, on \\ [:write_file], files \\ %{}),
      do: new(%TestFiles{kind: kind, on: on, files: VFS.Memory.new(files)})

    defp assert_hidden(text) do
      refute text =~ "db.internal"
      refute text =~ "oops"
    end

    defp assert_cause(cause, kind) do
      assert %FileError{operation: :write, path: "/x"} = cause
      assert Exception.message(cause) =~ TestFiles.secret()

      assert cause.kind ==
               %{raising: :error, throwing: :throw, exiting: :exit, malformed: :error}[kind]
    end

    test "when an evaluation ends with a write to save, it returns an error and keeps the state" do
      for kind <- @kinds do
        lua = failing(kind)

        assert {:error, error, lua} = Lua.eval(lua, ~S[kept = 1 f = io.open("x", "w") f:write("a") return 1])
        assert Exception.message(error) =~ "could not save /x (Input/output error)"
        assert_hidden(Exception.message(error))
        assert_cause(error.cause, kind)
        assert_cause(Lua.file_error(lua), kind)

        # The write was dropped, so the state goes on.
        assert {:ok, [1], _lua} = Lua.eval(lua, ~S[return kept])
      end
    end

    test "when the script closes the file, close says so" do
      for kind <- @kinds do
        script = ~S[f = io.open("x", "w") f:write("a") return f:close()]

        assert {:ok, [nil, message, 5], lua} = Lua.eval(failing(kind), script)
        assert message =~ "Input/output error"
        assert_hidden(message)
        assert_cause(Lua.file_error(lua), kind)
        assert {:ok, [], _lua} = Lua.eval(lua, "")
      end
    end

    test "when the close is inside pcall" do
      for kind <- @kinds do
        script = ~S[f = io.open("x", "w") f:write("a") return pcall(f.close, f)]

        assert {:ok, [true, nil, message, 5], _lua} = Lua.eval(failing(kind), script)
        assert_hidden(message)
      end
    end

    test "the error of the script stays its own" do
      for kind <- @kinds do
        script = ~S[f = io.open("x", "w") f:write("a") error("mine")]

        assert {:error, error, lua} = Lua.eval(failing(kind), script)
        assert Exception.message(error) =~ "mine"
        assert_hidden(Exception.message(error))
        assert_cause(Lua.file_error(lua), kind)
        assert_raise Lua.RuntimeException, ~r/mine/, fn -> Lua.eval!(failing(kind), script) end
      end
    end

    test "through call_function and the bang functions" do
      for kind <- @kinds do
        {_, lua} = run(failing(kind), ~S[function save() f = io.open("x", "w") f:write("a") return 1 end])

        assert {:error, error, _lua} = Lua.call_function(lua, [:save], [])
        assert Exception.message(error) =~ "could not save /x"
        assert_cause(error.cause, kind)

        error = assert_raise Lua.RuntimeException, ~r/could not save/, fn -> Lua.call_function!(lua, [:save], []) end
        assert_cause(error.cause, kind)

        error = assert_raise Lua.RuntimeException, ~r/could not save/, fn -> Lua.eval!(lua, "save()") end
        assert_cause(error.cause, kind)
        assert_hidden(Exception.message(error))
      end
    end

    test "Lua.files/1 and Lua.gc/2" do
      test = self()

      lua =
        Lua.set!(failing(:raising), [:peek], fn _args, state ->
          try do
            Lua.files(state)
          rescue
            e in Lua.RuntimeException -> send(test, {:raised, e})
          end

          {[], state}
        end)

      # The host function asked for the files and was told. The write is still
      # to be saved, so the end of the evaluation says it too.
      assert {:error, _error, _lua} = Lua.eval(lua, ~S[local f = io.open("x", "w") f:write("a") peek()])
      assert_received {:raised, error}
      assert_cause(error.cause, :raising)

      {:error, _error, lua} = Lua.eval(failing(:raising), ~S[io.open("x", "w"):write("a")])
      assert %Lua{} = Lua.gc(lua)
    end

    test "while looking up, reading or opening" do
      for kind <- @kinds, operation <- [:stat, :stream_read, :capabilities, :create] do
        lua = failing(kind, [operation], %{"/x" => "data"})
        mode = %{capabilities: "r+", create: "w"}[operation] || "r"
        script = "local f, m, n = io.open('x', '#{mode}') if not f then return m, n end return select(2, f:read('a'))"

        assert {:ok, results, lua} = Lua.eval(lua, script)
        assert_hidden(inspect(results))
        assert Enum.any?(results, &(&1 == 5 or (is_binary(&1) and &1 =~ "Input/output error")))
        assert %FileError{} = Lua.file_error(lua)
      end
    end

    test "while making the directories of a new file" do
      for kind <- @kinds do
        fs = %TestFiles{kind: kind, on: [:mkdir], files: %TestFiles{kind: :read_only, files: VFS.Memory.new()}}
        assert {:ok, [_value], _lua} = Lua.eval(new(fs), ~S[return (io.open("a/b", "w"))])
      end
    end

    test "Lua.file_error/1 is nil when nothing went wrong" do
      assert Lua.file_error(new()) == nil
      assert_raise ArgumentError, ~r/no file system/, fn -> Lua.file_error(Lua.new()) end
    end
  end

  describe "two handles on one file" do
    test "seeking a write handle to the end goes past what another wrote" do
      script = ~S"""
      local w = io.open("s", "w")
      local o = io.open("s", "a") o:write("hello") o:close()
      w:seek("end") w:write("X") w:close()
      return io.open("s"):read("a")
      """

      assert results(script) == ["helloX"]
    end

    test "seek from the end counts what another wrote" do
      script = ~S"""
      local w = io.open("s", "w")
      local o = io.open("s", "a") o:write("hello") o:close()
      local at = w:seek("end", -2)
      w:write("X") w:close()
      return at, io.open("s"):read("a")
      """

      assert results(script) == [3, "helXo"]
    end

    property "what is read, written and found agrees with a plain model" do
      check all(
              first <- member_of(~w(w w+ a a+ r+)),
              second <- member_of(~w(w w+ a a+ r+)),
              operations <- list_of(operation(), max_length: 12),
              max_runs: 500
            ) do
        {lines, expected, content} = model(%{"a" => first, "b" => second}, operations)

        script = """
        local out = {}
        local a = io.open("/f", "#{first}")
        local b = io.open("/f", "#{second}")
        #{Enum.join(lines, "\n")}
        pcall(a.close, a) pcall(b.close, b)
        return table.concat(out, ",")
        """

        {[seen], lua} = %{"/f" => "0123"} |> new() |> run(script)

        assert {seen, contents(lua)["/f"]} == {Enum.join(expected, ","), content}, script
      end
    end
  end

  describe "the last failure of the file system" do
    test "is forgotten when the next evaluation starts" do
      lua = failing(:raising, [:stream_read], %{"/x" => "data"})
      {_, lua} = run(lua, ~S[function read() return io.open("x"):read("a") end read()])
      assert %FileError{} = Lua.file_error(lua)

      assert {:ok, [], after_eval} = Lua.eval(lua, "")
      assert Lua.file_error(after_eval) == nil

      assert {:error, _error, after_error} = Lua.eval(lua, ~S[error("no")])
      assert Lua.file_error(after_error) == nil

      assert {[], after_bang} = Lua.eval!(lua, "")
      assert Lua.file_error(after_bang) == nil

      assert {:ok, ["a"], after_call} = Lua.call_function(lua, [:string, :lower], ["A"])
      assert Lua.file_error(after_call) == nil

      assert {["a"], after_call_bang} = Lua.call_function!(lua, [:string, :lower], ["A"])
      assert Lua.file_error(after_call_bang) == nil

      # The same call fails again, and is told again.
      assert {:ok, _results, again} = Lua.call_function(after_eval, :read, [])
      assert %FileError{} = Lua.file_error(again)
    end

    test "is not given as the cause of a later write that failed on its own" do
      lua = failing(:flaky)
      script = ~S[io.open("bad") local f = io.open("x", "w") f:write("a")]

      assert {:error, error, lua} = Lua.eval(lua, script)
      assert Exception.message(error) =~ "could not save /x"
      assert error.cause == nil
      assert %FileError{path: "/bad"} = Lua.file_error(lua)
    end

    test "is kept when a host function runs something inside the script" do
      lua =
        :raising
        |> failing([:stream_read], %{"/x" => "data"})
        |> Lua.set!([:nested], fn _args, state ->
          {[], state} = Lua.eval!(state, "return")
          {[], state}
        end)

      {_, lua} = run(lua, ~S[io.open("x"):read("a") nested()])
      assert %FileError{} = Lua.file_error(lua)
    end
  end

  describe "what the host gives has to be a file system" do
    test "a string is refused, and the message says what to give" do
      assert_raise ArgumentError, ~r"VFS.Memory.new/1", fn -> Sandbox.files("/etc") end
    end

    test "a list is refused" do
      assert_raise ArgumentError, ~r/expected a map of paths to contents/, fn -> Sandbox.files([{"/a", "1"}]) end
      assert_raise ArgumentError, ~r/expected a map of paths to contents/, fn -> Lua.put_files(new(), nil) end
    end

    test "a map can be mounted onto" do
      {_, lua} = run(new(%{"/a" => "1"}), ~S[io.open("/b", "w"):write("2"):close()])
      fs = VFS.mount(Lua.files(lua), "/ref", VFS.Memory.new(%{"/c" => "3"}))
      lua = Lua.put_files(lua, fs)

      assert {["1", "2", "3"], _lua} =
               run(lua, ~S[return io.open("/a"):read(), io.open("/b"):read(), io.open("/ref/c"):read()])
    end

    test "two mounts go in and come back" do
      fs = mounts(%{"/" => VFS.Memory.new(), "/data" => VFS.Memory.new()})
      {_, lua} = run(new(fs), ~S[io.open("/a", "w"):write("1"):close() io.open("/data/b", "w"):write("2"):close()])

      assert %VFS{} = back = Lua.files(lua)
      assert Enum.sort(Enum.map(VFS.mounts(back), &elem(&1, 0))) == ["/", "/data"]
      assert TestFiles.contents(back) == %{"/a" => "1", "/data/b" => "2"}
    end

    test "the value given back is the one to use with vfs" do
      lua = new(mounts(%{"/data" => VFS.Memory.new()}))
      {_, lua} = run(lua, ~S[io.open("/data/a", "w"):write("x"):close()])

      assert {:ok, "x", %VFS{}} = VFS.read_file(Lua.files(lua), "/data/a")
    end

    # `VFS.Memory` does not say how much it holds, so its fields are read. This
    # fails if a release of `vfs` renames them, and file work would be free.
    test "the files held in memory are still counted" do
      memory = VFS.Memory.new(%{"/a/b" => "", "/c" => ""})

      assert Backend.scan_size(memory, "/new", :write) >= 2
      assert Backend.scan_size(mounts(%{"/m" => memory}), "/m/new", :write) >= 2
    end
  end

  describe "a file system whose sizes and bytes do not agree" do
    # What is read to be written back has to be all of the file.
    for kind <- [:short_read, :zero_size, :nil_size], mode <- ["a", "a+", "r+"] do
      test "#{kind}, mode #{mode}: the file is left as it was" do
        lua = new(%TestFiles{kind: unquote(kind), files: VFS.Memory.new(%{"/a" => "important data"})})

        script = """
        local f = assert(io.open("/a", "#{unquote(mode)}"))
        local wrote, message = f:write("+")
        if wrote then wrote, message = f:close() end
        return wrote and true or false, message
        """

        assert {[false, message], lua} = Lua.eval!(lua, script)
        assert message =~ "Input/output error"
        assert Lua.files(lua).files |> VFS.read_file("/a") |> elem(1) == "important data"
      end
    end
  end

  describe "modes that read and write, on a file system that cannot be written" do
    test "w+ and a+ are refused at open" do
      fs = %TestFiles{kind: :read_only, files: VFS.Memory.new(%{"/f" => "x"})}

      for mode <- ["w+", "a+"], path <- ["f", "new"] do
        assert {[nil, message, 30], _lua} = run(new(fs), "return io.open('#{path}', '#{mode}')")
        assert message == "#{path}: Read-only file system"
      end
    end
  end

  describe "mounts and other file systems" do
    test "each at its own path" do
      fs = mounts(%{"/" => VFS.Memory.new(), "/data" => VFS.Memory.new(%{"/p.csv" => "apple,1\n"})})
      {[line], lua} = run(new(fs), ~S[io.open("/out", "w"):write("ok"):close() return io.open("/data/p.csv"):read()])

      assert line == "apple,1"
      assert contents(lua) == %{"/data/p.csv" => "apple,1\n", "/out" => "ok"}
    end

    test "a read-only one refuses at open" do
      fs =
        mounts(%{
          "/" => VFS.Memory.new(),
          "/ro" => %TestFiles{kind: :read_only, files: VFS.Memory.new(%{"/f" => "x"})}
        })

      assert {["x"], lua} = run(new(fs), ~S[return io.open("/ro/f"):read("a")])

      for mode <- ["w", "a", "r+"] do
        assert {[nil, "/ro/f: Read-only file system", 30], _lua} = run(lua, "return io.open('/ro/f', '#{mode}')")
      end
    end

    test "a write the file system refuses at the end of an evaluation is an error" do
      lua = new(%TestFiles{kind: :refusing, files: VFS.Memory.new(%{"/f" => ""})})
      script = ~S[f = io.open("f", "a") f:write("x") return 1]

      assert {:error, error, lua} = Lua.eval(lua, script)
      assert Exception.message(error) =~ "could not save /f (No space left on device)"

      assert_raise Lua.RuntimeException, ~r/could not save/, fn -> Lua.eval!(lua, script) end

      assert {[nil, "No space left on device", 28], _lua} =
               run(lua, ~S[f = io.open("f", "a") f:write("x") return f:close()])
    end
  end
end
