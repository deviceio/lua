# Giving scripts files

Scripts often want to read some input, keep notes, and write a result. You can
let them, with Lua's own `io`, `os` and `lfs` functions, over files that are
not on your disk. You choose what they see and you read what they wrote.

```elixir
files = Lua.Files.memory(%{"/in/prices.csv" => "apple,3\npear,5\n"})
lua = Lua.new(sandbox: Lua.Sandbox.files(files))

{_, lua} =
  Lua.eval!(lua, ~S"""
  local total = 0
  for line in io.lines("/in/prices.csv") do
    total = total + tonumber(line:match(",(%d+)$"))
  end
  local out = io.open("/out/total.txt", "w")
  out:write(total, "\n")
  out:close()
  """)

{:ok, "8\n"} = Lua.Files.read(Lua.files(lua), "/out/total.txt")
```

A map of paths to contents is shorthand, so `Lua.Sandbox.files(%{})` gives a
script an empty file system. A path given as a string is refused: no directory
of your machine is opened by its name.

## The files are part of the state

A file system is a plain value inside the `%Lua{}`. Writing to it returns a new
state, as every evaluation does, and the state you had still has the old files.
Nothing is shared between two states made from the same files.

When a script raises, `eval!/3` raises and you keep the state you had before
the call, without what the script wrote. `call_function/3` hands back the state
of a failed call, with its files.

## Reading what a script did

| | |
| --- | --- |
| `Lua.files(lua)` | the file system, with everything written to it |
| `Lua.Files.read(fs, path)` | `{:ok, content}` or `{:error, :enoent}` |
| `Lua.Files.contents(fs)` | every file, as a map |
| `Lua.Files.diff(before, later)` | what was added, changed and removed |
| `Lua.put_files(lua, fs)` | gives a state other files |

```elixir
lua = Lua.new(sandbox: Lua.Sandbox.files(%{"/notes.txt" => "buy milk\n"}))
before = Lua.files(lua)

{_, lua} = Lua.eval!(lua, ~S[io.open("/notes.txt", "a"):write("call Ada\n"):close()])

%{added: %{}, changed: %{"/notes.txt" => "buy milk\ncall Ada\n"}, removed: []} =
  Lua.Files.diff(before, Lua.files(lua))
```

## Mounting several file systems

```elixir
files =
  Lua.Files.mounts(%{
    "/" => Lua.Files.memory(),
    "/reference" => Lua.Files.memory(%{"/units.txt" => "m,cm,mm"})
  })

lua = Lua.new(sandbox: Lua.Sandbox.files(files))
{["m,cm,mm"], _lua} = Lua.eval!(lua, ~S[return io.open("/reference/units.txt"):read("a")])
```

## What scripts can call

`Lua.Sandbox.files/3` opens every `io` function but `io.popen`, and
`os.remove`, `os.rename` and `os.tmpname`, and adds `lfs.dir`,
`lfs.attributes`, `lfs.mkdir`, `lfs.rmdir` and `lfs.currentdir`. They behave as
in Lua 5.3 and LuaFileSystem, with these differences:

- The current directory is always `/`, and `..` stops there.
- Writing a file makes the directories above it.
- `os.rename` moves files, not directories.
- There are no permissions, links or locks.
- `require`, `loadfile` and `dofile` do not read these files.

Block or remove what you do not want. Five functions open a file by its path,
so to stop scripts from opening files, block all five:

```elixir
files = %{"/a.txt" => "a"}

sandbox =
  Lua.Sandbox.files(files)
  |> Lua.Sandbox.block(~w(io.open io.lines io.input io.output io.tmpfile))
```

## Closing files

What a script writes is saved when it closes or flushes the file, and at the
end of the evaluation. A script should close what it opens: a file it no longer
refers to counts as open until the state is garbage collected (see `Lua.gc/2`,
or make the state with `gc: :auto`).

## What a script prints

`print`, `io.write` and `io.stderr` go to your stdout. Give `Lua.new/1` a
`:stdout` function to take them instead:

```elixir
{:ok, out} = StringIO.open("")
lua = Lua.new(sandbox: Lua.Sandbox.files(%{}), stdout: &IO.binwrite(out, &1))

{_, _lua} = Lua.eval!(lua, ~S[print("one") io.write("two")])

{_, "one\ntwo"} = StringIO.contents(out)
```

## Limits

What scripts add is limited. Each limit is an option of `Lua.Sandbox.files/3`:

| Option | Default | |
| --- | --- | --- |
| `:max_file_bytes` | 16 MB | the size of a file a script writes |
| `:max_total_bytes` | 64 MB | the bytes scripts add, over the life of the state |
| `:max_files` | 1,000 | the files scripts make |
| `:max_open` | 256 | the files open at once |
| `:max_path_bytes` | 1,024 | the length of a path |
| `:max_path_depth` | 32 | the names in a path |

```elixir
lua = Lua.new(sandbox: Lua.Sandbox.files(%{}, max_file_bytes: 4))

{[nil, "File too large", 27], _lua} =
  Lua.eval!(lua, ~S[return io.open("/big.txt", "w"):write("too long")])
```

The files you put in do not count. They do make a script's calls cost more.

With `:max_instructions`, file work is paid for from the same budget as other
work, before it is done: the bytes named, read and written, the whole size of a
file that is saved, and the number of files that have to be looked through. See
`Lua.Files`.

## Writing your own file system

This section follows the [`vfs`](https://hex.pm/packages/vfs) package, which
has not reached 1.0, so it may change with its releases.

To keep files somewhere else, such as a database, implement the
`VFS.Mountable` protocol for a struct of yours and give that struct to
`Lua.Sandbox.files/3`, or mount it with `Lua.Files.mounts/1`. Add `vfs` to
your own dependencies when you do.

- Your code runs in the process that runs the script, while it waits, and the
  instruction budget cannot stop it. Give your own calls timeouts.
- A script chooses the paths. Keep every one of them inside what belongs to
  this script, such as one tenant's rows.
- Writes reach your storage as the script makes them. A script that fails later
  does not undo them.
- If your code raises, throws or exits, the script gets an input or output
  error and `Lua.file_error/1` gives you the original. A write that cannot be
  saved makes the evaluation return an error.
