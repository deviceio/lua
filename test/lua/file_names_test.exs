defmodule Lua.FileNamesTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Lua.Sandbox
  alias Lua.TestFiles

  defp new(files \\ %{}, opts \\ [], lua_opts \\ []) do
    Lua.new([sandbox: Sandbox.files(files, opts)] ++ lua_opts)
  end

  defp mounts(table), do: Enum.reduce(table, VFS.new(), fn {at, fs}, vfs -> VFS.mount(vfs, at, fs) end)

  defp run(lua, script), do: Lua.eval!(lua, script)
  defp results(files, script), do: files |> new() |> run(script) |> elem(0)
  defp contents(lua), do: lua |> Lua.files() |> TestFiles.contents()
  defp directories(lua), do: lua |> Lua.files() |> directories("/")

  defp directories(fs, path) do
    {:ok, names, fs} = VFS.readdir(fs, path)

    Enum.flat_map(names, fn name ->
      child = VFS.Path.join(path, name)

      case VFS.stat(fs, child) do
        {:ok, %{type: :directory}, fs} -> [child | directories(fs, child)]
        {:ok, _file, _fs} -> []
      end
    end)
  end

  describe "os.remove" do
    test "removes a file, and an empty directory" do
      lua = new(%{"/d/a" => "1"})

      {[true, true, nil | _], lua} =
        run(lua, ~S[return os.remove("d/a"), lfs.mkdir("e") and os.remove("e"), io.open("d/a")])

      assert contents(lua) == %{}
    end

    test "answers with the path and the number of what is wrong" do
      files = %{"/d/a" => "1"}

      assert [nil, "nope: No such file or directory", 2] = results(files, ~S[return os.remove("nope")])
      assert [nil, "d: Directory not empty", 39] = results(files, ~S[return os.remove("d")])
      assert [nil, "/: Permission denied", 13] = results(files, ~S[return os.remove("/")])
      assert [nil, "d/a/b: " <> _, _] = results(files, ~S[return os.remove("d/a/b")])
    end

    test "a file that was open cannot be used any more, and stays removed" do
      lua = new()

      {results, lua} =
        run(lua, ~S"""
        local f = io.open("a", "w")
        f:write("lost")
        os.remove("a")
        local a, b = f:write("more")
        local c, d = f:read()
        return a, b, c, d, f:close()
        """)

      assert [nil, "Bad file descriptor", nil, "Bad file descriptor", true] = results
      assert contents(lua) == %{}
    end

    test "gives the room back" do
      lua = new(%{}, max_files: 1, max_total_bytes: 4)

      script = ~S"""
      for i = 1, 20 do
        io.open("f" .. i, "w"):write("four"):close()
        assert(os.remove("f" .. i))
      end
      """

      assert {[], _lua} = run(lua, script)
    end
  end

  describe "os.rename" do
    test "moves a file, over another, and makes the directories" do
      lua = new(%{"/a" => "new", "/b" => "old"})
      {[true, true], lua} = run(lua, ~S[return os.rename("a", "b"), os.rename("b", "x/y/z")])

      assert contents(lua) == %{"/x/y/z" => "new"}
    end

    test "a file renamed to itself stays" do
      lua = new(%{"/a" => "kept"})
      {[true], lua} = run(lua, ~S[return os.rename("a", "/./a")])

      assert contents(lua) == %{"/a" => "kept"}
    end

    test "names no file in its message" do
      files = %{"/d/a" => "1"}

      assert [nil, "No such file or directory", 2] = results(files, ~S[return os.rename("nope", "b")])
      assert [nil, "Operation not supported", 95] = results(files, ~S[return os.rename("d", "e")])
      assert [nil, "Is a directory", 21] = results(files, ~S[return os.rename("d/a", "d")])
      assert results(files, ~S[os.rename("d/a", "d/a/b") return io.open("d/a"):read("a")]) == ["1"]
    end

    test "what was not yet saved moves too, and an open file follows" do
      lua = new()

      {[], lua} =
        run(lua, ~S"""
        local f = io.open("a", "w")
        f:write("one ")
        os.rename("a", "b")
        f:write("two")
        f:close()
        """)

      assert contents(lua) == %{"/b" => "one two"}
    end

    test "at the limits, a file can still be moved, and the count holds" do
      lua = new(%{}, max_files: 1, max_total_bytes: 4)

      {results, lua} =
        run(lua, ~S"""
        io.open("a", "w"):write("four"):close()
        assert(os.rename("a", "b"))
        local ok, message = io.open("c", "w")
        return message
        """)

      assert ["c: No space left on device"] = results
      assert contents(lua) == %{"/b" => "four"}
    end

    test "a file of the host that is over the size limit is not copied" do
      lua = new(%{"/big" => "12345"}, max_file_bytes: 4)

      assert {[nil, "File too large", 27], lua} = run(lua, ~S[return os.rename("big", "b")])
      assert contents(lua) == %{"/big" => "12345"}
    end

    test "leaves both files when the new one cannot be written" do
      for kind <- [:refusing, :read_only] do
        files = %TestFiles{kind: kind, files: VFS.Memory.new(%{"/a" => "1", "/b" => "2"})}
        {[nil, _message, _number], lua} = run(new(files), ~S[return os.rename("a", "b")])

        assert contents(lua) == %{"/a" => "1", "/b" => "2"}
      end
    end
  end

  describe "os.tmpname" do
    test "makes an empty file under /tmp" do
      {[first, second, ""], lua} =
        run(new(), ~S[local a, b = os.tmpname(), os.tmpname() return a, b, io.open(a):read("a")])

      assert first != second
      assert contents(lua) == %{first => "", second => ""}
    end

    test "raises when there is no room" do
      lua = new(%{}, max_files: 0)

      assert_raise Lua.RuntimeException, ~r/unable to generate a unique filename/, fn ->
        run(lua, "os.tmpname()")
      end
    end
  end

  describe "lfs" do
    test "is not there without files" do
      assert results(%{}, "return type(lfs)") == ["table"]
      assert {[nil], _} = Lua.eval!(Lua.new(), "return lfs")
      assert {[nil], _} = Lua.eval!(Lua.new(sandbox: Sandbox.trusted()), "return lfs")
      assert_raise ArgumentError, ~r/Lua.Sandbox.files/, fn -> Sandbox.allow(:lfs) end
    end

    test "require gives it when require is allowed" do
      sandbox = Sandbox.default() |> Sandbox.allow("require") |> Sandbox.files(%{})

      assert {[true], _} = Lua.eval!(Lua.new(sandbox: sandbox), ~S[return require("lfs") == lfs])
    end

    test "one function can be blocked or removed" do
      blocked = %{} |> Sandbox.files() |> Sandbox.block("lfs.mkdir")

      assert_raise Lua.RuntimeException, ~r/lfs.mkdir.*sandboxed/, fn ->
        Lua.eval!(Lua.new(sandbox: blocked), ~S[lfs.mkdir("a")])
      end

      removed = %{} |> Sandbox.files() |> Sandbox.remove(:lfs)
      assert {[nil], _} = Lua.eval!(Lua.new(sandbox: removed), "return lfs")
    end

    test "the sandbox of a state rebuilds a state with it" do
      sandbox = %{} |> Sandbox.files() |> Sandbox.block("lfs.mkdir")
      again = Lua.new(sandbox: Sandbox.of(Lua.new(sandbox: sandbox)))

      assert {["/"], _} = Lua.eval!(again, "return lfs.currentdir()")
      assert_raise Lua.RuntimeException, ~r/sandboxed/, fn -> Lua.eval!(again, ~S[lfs.mkdir("a")]) end
    end

    test "dir lists a directory, from the top with no path" do
      files = %{"/b" => "", "/a/x" => "", "/a/y/z" => ""}
      script = ~S|local t = {} for name in lfs.dir(...) do t[#t + 1] = name end return table.concat(t, " ")|

      assert {[". .. a b"], _} = Lua.eval!(new(files), script)

      assert results(files, ~S|local t = {} for n in lfs.dir("a") do t[#t+1] = n end return table.concat(t, " ")|) ==
               [". .. x y"]
    end

    test "dir hands out a directory object that can be closed" do
      script = ~S"""
      local next, listing = lfs.dir("/")
      local first = listing:next()
      listing:close()
      listing:close()
      return first, next()
      """

      for lua_opts <- [[], [gc: :auto]] do
        assert {[".", nil], _} = %{"/a" => ""} |> new([], lua_opts) |> run(script)
      end
    end

    test "a directory stays when its last file goes" do
      script = ~S"""
      assert(os.rename("inbox/a", "done/a"))
      local t = {} for name in lfs.dir("inbox") do t[#t + 1] = name end
      assert(os.remove("done/a"))
      assert(lfs.attributes("done", "mode") == "directory")
      assert(lfs.rmdir("done"))
      assert(lfs.rmdir("inbox"))
      return table.concat(t, " "), lfs.attributes("/inbox")
      """

      assert [". ..", nil, _message, 2] = results(%{"/inbox/a" => "1"}, script)
    end

    test "a path below a file is not a directory" do
      for call <- [~S|os.remove("a/z")|, ~S|os.rename("a/z", "b")|, ~S|lfs.rmdir("a/z")|] do
        assert [nil, message, 20] = results(%{"/a" => ""}, "return " <> call)
        assert message =~ "Not a directory"
      end
    end

    test "an empty file is renamed where a range past the end is refused" do
      lua = new(%TestFiles{kind: :strict_range, files: VFS.Memory.new(%{"/a" => ""})})
      {[true], lua} = run(lua, ~S|return os.rename("a", "b")|)

      assert contents(lua) == %{"/b" => ""}
    end

    test "rename keeps the source when not all of it can be read" do
      for kind <- [:short_read, :zero_size, :nil_size] do
        lua = new(%TestFiles{kind: kind, files: VFS.Memory.new(%{"/a" => "important data"})})

        assert {[nil, message, 5], lua} = Lua.eval!(lua, ~S|return os.rename("a", "b")|)
        assert message =~ "Input/output error"

        fs = Lua.files(lua).files
        assert {:ok, "important data", _} = VFS.read_file(fs, "/a")
        assert {:error, _} = VFS.read_file(fs, "/b")
      end
    end

    test "dir raises for what it cannot list" do
      for {path, message} <- [{"nope", "No such file or directory"}, {"a", "Not a directory"}] do
        assert_raise Lua.RuntimeException, ~r/cannot open #{path}: #{message}/, fn ->
          results(%{"/a" => ""}, ~s[lfs.dir("#{path}")])
        end
      end
    end

    test "a listing goes on through collections" do
      script = ~S"""
      local t = {}
      for name in lfs.dir("/") do
        collectgarbage()
        t[#t + 1] = name
      end
      return table.concat(t, " ")
      """

      for lua_opts <- [[], [gc: :auto]] do
        assert {[". .. a b c"], _} = %{"/a" => "", "/b" => "", "/c" => ""} |> new([], lua_opts) |> run(script)
      end
    end

    test "a finished listing keeps giving nil" do
      script = ~S[local next = lfs.dir("/") for i = 1, 5 do next() end return next()]

      assert results(%{"/a" => ""}, script) == [nil]
    end

    test "attributes gives the type, size and time" do
      files = %{"/d/a" => "12345"}

      assert ["file", 5, true] =
               results(files, ~S[local t = lfs.attributes("d/a") return t.mode, t.size, t.modification >= 0])

      assert ["directory"] = results(files, ~S[return lfs.attributes("d", "mode")])
      assert [true, "file"] = results(files, ~S[local t = {} return lfs.attributes("d/a", t) == t, t.mode])

      assert [nil, "nope: No such file or directory", 2] = results(files, ~S[return lfs.attributes("nope")])

      assert_raise Lua.RuntimeException, ~r/invalid attribute name/, fn ->
        results(files, ~S[lfs.attributes("d", "inode")])
      end
    end

    test "mkdir and rmdir" do
      lua = new(%{"/f" => ""})

      {results, _lua} =
        run(lua, ~S"""
        local made = lfs.mkdir("d")
        local _, taken = lfs.mkdir("d")
        local _, deep = lfs.mkdir("x/y")
        local _, under = lfs.mkdir("f/y")
        local _, file = lfs.rmdir("f")
        io.open("d/a", "w"):close()
        local _, full = lfs.rmdir("d")
        os.remove("d/a")
        return made, taken, deep, under, file, full, lfs.rmdir("d"), lfs.attributes("d")
        """)

      assert [
               true,
               "d: File exists",
               "x/y: No such file or directory",
               "f/y: Not a directory",
               "f: Not a directory",
               "d: Directory not empty",
               true,
               nil | _
             ] = results
    end
  end

  describe "limits" do
    test "directories are limited, however they are made" do
      lua = new(%{}, max_files: 3)

      assert {[3, "No space left on device"], _} =
               run(lua, ~S"""
               local n = 0
               while lfs.mkdir("d" .. n) do n = n + 1 end
               return n, select(2, lfs.mkdir("more")):match(": (.*)")
               """)
    end

    test "a directory that stays after its file is removed still counts" do
      {[made, message], lua} =
        run(new(%{}, max_files: 10), ~S"""
        local made, message = 0
        for i = 1, 5000 do
          local f, m = io.open("d" .. i .. "/x", "w")
          if f then
            made = made + 1
            f:close()
            os.remove("d" .. i .. "/x")
          else
            message = m
          end
        end
        return made, message
        """)

      assert {made, message} == {10, "d5000/x: No space left on device"}
      assert length(directories(lua)) == 10
    end

    test "a directory that stays after its file is moved away still counts" do
      {[moved], lua} =
        run(new(%{}, max_files: 10), ~S"""
        io.open("d0/x", "w"):close()
        local at, moved = "d0/x", 0
        for i = 1, 3000 do
          local to = "d" .. i .. "/x"
          if os.rename(at, to) then
            at, moved = to, moved + 1
          end
        end
        return moved
        """)

      assert moved == 9
      assert length(directories(lua)) == 10
      assert map_size(contents(lua)) == 1
    end

    test "deep new paths count every name in them" do
      {[made], lua} =
        run(new(%{}, max_files: 60), ~S"""
        local made = 0
        for i = 1, 300 do
          local path = "d" .. i .. string.rep("/a", 25) .. "/x"
          local f = io.open(path, "w")
          if f then
            made = made + 1
            f:close()
            os.remove(path)
          end
        end
        return made
        """)

      assert made == 2
      assert length(directories(lua)) == 52
    end

    property "a script never makes more files or directories than the limit" do
      name = member_of(~w(a b a/a a/b b/a a/a/a b/b/b c/d/e/f f))

      operation =
        one_of([
          map(name, &"local f = io.open('#{&1}', 'w') if f then f:close() end"),
          map(name, &"local f = io.open('#{&1}', 'a') if f then f:write('x') f:close() end"),
          map(name, &"os.remove('#{&1}')"),
          map({name, name}, fn {from, to} -> "os.rename('#{from}', '#{to}')" end),
          map(name, &"lfs.mkdir('#{&1}')"),
          map(name, &"lfs.rmdir('#{&1}')"),
          constant("pcall(os.tmpname)"),
          constant("local f = io.tmpfile() if f then f:close() end")
        ])

      check all(
              limit <- integer(0..6),
              operations <- list_of(operation, max_length: 40),
              max_runs: 300
            ) do
        {_, lua} = run(new(%{}, max_files: limit), Enum.join(operations, "\n"))
        script = inspect({limit, operations})

        assert length(directories(lua)) <= limit, script
        assert map_size(contents(lua)) <= limit, script
      end
    end

    test "a file system that wants its directories made gets them, within the limit" do
      files = %TestFiles{kind: :strict, files: VFS.Memory.new()}

      {[true], lua} = run(new(files, max_files: 3), ~S[return io.open("a/b/f", "w"):write("x"):close()])
      assert contents(lua) == %{"/a/b/f" => "x"}

      assert {[nil, "c/d/e/f/g: No space left on device", 28], _} =
               run(new(files, max_files: 3), ~S[return io.open("c/d/e/f/g", "w")])
    end

    test "hostile paths are refused the same way everywhere" do
      long = String.duplicate("n", 5_000)

      for path <- ["", "a\0b", long], call <- ["os.remove", "lfs.mkdir", "lfs.rmdir", "lfs.attributes"] do
        assert {[nil, message, number], _} = Lua.eval!(Lua.set!(new(), [:path], path), "return #{call}(path)")
        assert is_binary(message) and is_integer(number)
      end

      lua = new(%{"/a" => "1"})
      {[true], lua} = run(lua, ~S[return os.rename("../../a", "/../../etc/passwd")])
      assert contents(lua) == %{"/etc/passwd" => "1"}
    end

    test "a loop of name operations ends with the budget" do
      files = Map.new(1..5_000, &{"/f#{&1}", ""})

      for call <- [~S[lfs.attributes("f1")], ~S[os.rename("f1", "f1b") os.rename("f1b", "f1")], ~S[lfs.dir("/")]] do
        lua = new(files, [], max_instructions: 1_000_000)

        assert_raise Lua.RuntimeException, ~r/instruction/, fn ->
          run(lua, "while true do #{call} end")
        end
      end
    end

    test "read-only files are not changed" do
      files = %TestFiles{kind: :read_only, files: VFS.Memory.new(%{"/d/a" => "1"})}

      for script <- [
            ~S[return os.remove("d/a")],
            ~S[return os.rename("d/a", "b")],
            ~S[return lfs.mkdir("e")]
          ] do
        assert {[nil, message, 30], lua} = run(new(files), script)
        assert message =~ "Read-only file system"
        assert contents(lua) == %{"/d/a" => "1"}
      end
    end

    test "a file system that fails says nothing about itself" do
      for kind <- [:raising, :throwing, :exiting, :malformed],
          {on, script} <- [
            {:rm, ~S[return os.remove("a")]},
            {:rm, ~S[return os.rename("a", "b")]},
            {:mkdir, ~S[return lfs.mkdir("e")]},
            {:stat, ~S[return lfs.attributes("a")]},
            {:readdir, ~S[return pcall(lfs.dir, "/")]}
          ] do
        files = %TestFiles{kind: kind, files: VFS.Memory.new(%{"/a" => "1"}), on: [on]}
        {results, _lua} = run(new(files), script)

        assert [first | _] = results
        assert first in [nil, false]
        refute inspect(results) =~ TestFiles.secret()
      end
    end
  end

  describe "when a file system does less than it should" do
    test "a rename that leaves both files cannot go on past the limits" do
      files = %TestFiles{kind: :raising, files: VFS.Memory.new(%{"/a" => "four"}), on: [:rm]}
      lua = new(files, max_files: 1, max_total_bytes: 4)

      {[count], lua} =
        run(lua, ~S"""
        local from = "a"
        for i = 1, 5 do
          os.rename(from, "b" .. i)
          if io.open("b" .. i) then from = "b" .. i end
        end
        local count = 0
        for i = 1, 5 do if io.open("b" .. i) then count = count + 1 end end
        return count
        """)

      assert count == 1
      assert map_size(contents(lua)) == 2
    end

    test "a check of what can be written that fails is a failure like any other" do
      files = %TestFiles{kind: :raising, files: VFS.Memory.new(%{"/a" => "1", "/d/x" => ""}), on: [:capabilities]}

      for script <- [
            ~S[return os.remove("a")],
            ~S[return os.rename("a", "b")],
            ~S[return lfs.mkdir("e")],
            ~S[return lfs.rmdir("d")],
            ~S[return pcall(os.tmpname)]
          ] do
        {[first | _] = results, lua} = run(new(files), script)

        assert first in [nil, false]
        refute inspect(results) =~ TestFiles.secret()
        assert %Lua.FileError{} = Lua.file_error(lua)
      end
    end

    test "a listing takes no more names than the budget pays for" do
      files = %TestFiles{kind: :endless, files: VFS.Memory.new()}

      {[false, message], _lua} = run(new(files, [], max_instructions: 1_000), ~S[return pcall(lfs.dir, "/")])
      assert message =~ "instruction budget"

      assert {[false, "cannot open /: " <> _], _lua} = run(new(files), ~S[return pcall(lfs.dir, "/")])
    end
  end

  describe "what is charged and shown" do
    test "a wrong name of an attribute is refused before the file is looked at" do
      files = Map.new(1..5_000, &{"/d/f#{&1}", ""})
      script = ~S|for i = 1, 20 do assert(not pcall(lfs.attributes, "/d", "invalid")) end|

      {[], lua} = run(new(files, [], max_instructions: 10_000), script)

      assert lua.state.instruction_count < 1_000
    end

    test "a path that is too long is not repeated in the message" do
      for call <- ["os.remove(p)", "lfs.mkdir(p)", "lfs.rmdir(p)", "lfs.attributes(p)", "pcall(lfs.dir, p)"] do
        script = ~s|local p = string.rep("a", 100000) local _, message = #{call} return message|
        {[message], _lua} = run(new(), script)

        assert message =~ "File name too long"
        assert byte_size(message) < 100
      end
    end

    test "a temporary name the limits would refuse is not given out" do
      for opts <- [[max_path_depth: 1], [max_path_bytes: 5]] do
        {[false, message], lua} = run(new(%{}, opts), ~S[return pcall(os.tmpname)])

        assert message =~ "File name too long"
        assert contents(lua) == %{}
      end
    end

    test "where a file system is mounted cannot be removed" do
      mounts = mounts(%{"/" => VFS.Memory.new(), "/data" => VFS.Memory.new()})

      for script <- [~S[return os.remove("/data")], ~S[return lfs.rmdir("/data")]] do
        {[nil, message, 13], lua} = run(new(mounts), script)

        assert message =~ "Permission denied"
        assert {["directory"], _lua} = run(lua, ~S[return lfs.attributes("/data", "mode")])
      end
    end
  end
end
