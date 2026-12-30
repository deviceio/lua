# Giving scripts files

Scripts often want to read some input, keep notes, and write a result. You can
let them, with Lua's own `io`, `os` and `lfs` functions, over files that are
not on your disk. You choose what they see and you read what they wrote.

```elixir
lua = Lua.new(sandbox: Lua.Sandbox.files(%{"/in/prices.csv" => "apple,3\npear,5\n"}))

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

{:ok, "8\n", _fs} = VFS.read_file(Lua.files(lua), "/out/total.txt")
```

A path given as a string is refused: no directory of your machine is opened by
its name.

## A file system is a `VFS` value

The files are a value of the [`vfs`](https://hexdocs.pm/vfs) package, and you
read and write them with its functions. A map of paths to contents is shorthand
for a mount table with one file system in memory. Anything that implements
`VFS.Mountable` works too, such as what `VFS.Memory.new/1` returns.

If your application calls `VFS` itself, list `{:vfs, "~> 0.1.0"}` in your own
dependencies. Mix does not warn when it is missing. `vfs` has not reached 1.0,
so a new minor version may change it.

```elixir
files =
  VFS.new()
  |> VFS.mount("/", VFS.Memory.new())
  |> VFS.mount("/reference", VFS.Memory.new(%{"/units.txt" => "m,cm,mm"}))

lua = Lua.new(sandbox: Lua.Sandbox.files(files))
{["m,cm,mm"], _lua} = Lua.eval!(lua, ~S[return io.open("/reference/units.txt"):read("a")])
```

## The files are part of the state

A file system is a plain value inside the `%Lua{}`. Writing to it returns a new
state, as every evaluation does, and the state you had still has the old files.
Nothing is shared between two states made from the same files.

When a script raises, `eval!/3` raises and you keep the state you had before
the call, without what the script wrote. `call_function/3` hands back the state
of a failed call, with its files.

## Reading what a script did

`Lua.files/1` returns the file system with everything written to it. Read the
files you care about with `VFS.read_file/2`, and list a directory with
`VFS.readdir/2`. To give a state other files, or one more file from your side,
use `Lua.put_files/2`.

```elixir
lua = Lua.new(sandbox: Lua.Sandbox.files(%{"/notes.txt" => "buy milk\n"}))
{_, lua} = Lua.eval!(lua, ~S[io.open("/notes.txt", "a"):write("call Ada\n"):close()])

{:ok, "buy milk\ncall Ada\n", fs} = VFS.read_file(Lua.files(lua), "/notes.txt")
{:ok, names, fs} = VFS.readdir(fs, "/")
["notes.txt"] = Enum.to_list(names)

{:ok, fs} = VFS.write_file(fs, "/answer.txt", "42")
lua = Lua.put_files(lua, fs)
{[42], _lua} = Lua.eval!(lua, ~S[return io.open("/answer.txt"):read("n")])
```

## Sharing files with a shell

Because the files are a `VFS` value, another tool that works on one can be given
the same files. A shell that keeps its file system as a `VFS` value can write
some, hand them to a script, and read what the script wrote: pass the shell's
file system to `Lua.Sandbox.files/3`, and give the shell `Lua.files/1` when the
script is done. The two do not share changes by themselves, so hand the value
over each time.

## What scripts can call

`Lua.Sandbox.files/3` opens every `io` function but `io.popen`, and
`os.remove`, `os.rename` and `os.tmpname`, and adds `lfs.dir`,
`lfs.attributes`, `lfs.mkdir`, `lfs.rmdir` and `lfs.currentdir`. They behave as
in Lua 5.3 and LuaFileSystem, with these differences:

- The current directory is always `/`, and `..` stops there.
- Writing a file makes the directories above it, and they stay when the file
  goes.
- `os.rename` moves files, not directories.
- There are no permissions, links or locks.
- `require`, `loadfile` and `dofile` do not read these files.

Block or remove what you do not want. To stop scripts opening files, block
every function that takes a path to open:

```elixir
files = %{"/a.txt" => "a"}

sandbox =
  Lua.Sandbox.files(files)
  |> Lua.Sandbox.block(~w(io.open io.lines io.input io.output io.tmpfile))
```

With `os.remove` blocked, `os.rename` and `io.open(path, "w")` can still empty
or replace a file. To stop scripts changing files, block all of `os.remove`,
`os.rename`, `os.tmpname`, `lfs.mkdir`, `lfs.rmdir`, `io.open`, `io.output` and
`io.tmpfile`, which leaves reading through `io.lines` and `io.input`.

## Closing files

What a script writes is saved when it closes or flushes the file, and at the
end of the evaluation, however that ends: with a result, an error, a `throw` or
an `exit` of one of your functions, or a script stopped by its instruction
budget or deadline. A script should close what it opens: a file it no longer
refers to counts as open until the state is garbage collected (see `Lua.gc/2`,
or make the state with `gc: :auto`).

A function of yours that runs Lua must return the state it got back, or raise
the error unchanged, or what that Lua wrote can be lost.

A process that is killed runs nothing more, so it cannot save: what was not
saved yet is lost, and a file the script opened with `"w"` was already emptied.
This is so for `Process.exit(pid, :kill)`, an exit signal from a linked process,
and a `Task` that is shut down. To bound how long a script runs, use
`Lua.set_deadline/2`, which stops it and saves.

## What a script prints

`print` and `io.write` go to your stdout, and `io.stderr` to your stderr. Give
`Lua.new/1` a `:stdout` function to take all of it instead, and a `:stderr`
function too to keep what goes to `io.stderr` apart. Each is given the bytes a
script wrote, so a `StringIO` is opened with `encoding: :latin1` to keep them as
they are:

```elixir
{:ok, out} = StringIO.open("", encoding: :latin1)
lua = Lua.new(sandbox: Lua.Sandbox.files(%{}), stdout: &IO.binwrite(out, &1))

{_, _lua} = Lua.eval!(lua, ~S[print("café") io.write("two")])

{_, "café\ntwo"} = StringIO.contents(out)
```

Each call costs a script instructions for itself and for the bytes passed, so
`:max_instructions` bounds the output. A host that collects it should also set a
limit of its own on what it keeps.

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

The directories a script makes are limited to `:max_files` too, apart from its
files, whether it makes them with `lfs.mkdir` or by writing or moving a file
into a directory that is not there. With no room for one, what would make it
fails with `No space left on device`, and nothing is made or moved. Removing a
directory gives its room back.

```elixir
lua = Lua.new(sandbox: Lua.Sandbox.files(%{}, max_file_bytes: 4))

{[nil, "File too large", 27], _lua} =
  Lua.eval!(lua, ~S[return io.open("/big.txt", "w"):write("too long")])
```

The files you put in do not count. They do make a script's calls cost more.

With `:max_instructions`, file work is paid for from the same budget as other
work, before it is done: the bytes named, read and written, the whole size of a
file that is saved, and the number of files that have to be looked through. See
the documentation of `Lua.Sandbox`.

## Writing your own file system

This section follows `vfs`, so it may change with its releases.

To keep files somewhere else, such as a database, implement the
`VFS.Mountable` protocol for a struct of yours and give that struct to
`Lua.Sandbox.files/3`, or mount it with `VFS.mount/3`.

- Your code runs in the process that runs the script, while it waits, and the
  instruction budget cannot stop it. Give your own calls timeouts.
- A script chooses the paths. Keep every one of them inside what belongs to
  this script, such as one tenant's rows.
- Writes reach your storage as the script saves them, and at the end of the
  evaluation at the latest. A script that fails later does not undo them.
- If your code raises, throws or exits, the script gets an input or output
  error and `Lua.file_error/1` gives you the original. A write that cannot be
  saved makes the evaluation return an error.
- Report the true size of a file. One whose bytes do not add up to its size is
  never written back.
