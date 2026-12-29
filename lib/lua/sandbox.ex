defmodule Lua.Sandbox do
  @moduledoc """
  Chooses which standard-library functions a script can call.

  `Lua.new/0` already gives scripts a safe selection. Use this module to open
  something it closes, or to close something it opens. Build a sandbox, then
  give it to `Lua.new/1`:

      iex> alias Lua.Sandbox
      iex> lua = Lua.new(sandbox: Sandbox.allow("os.getenv"))
      iex> {[kind], _lua} = Lua.eval!(lua, ~S[return type(os.getenv("HOME"))])
      iex> kind
      "string"

  | Start from | |
  | --- | --- |
  | `default/0` | what `Lua.new/0` uses, for scripts you did not write |
  | `none/0` | no function at all, to add to |
  | `only/1` | these functions and no others |
  | `trusted/0` | every function there is, for scripts you trust like your own code |

  | Change it with | |
  | --- | --- |
  | `allow/2` | the function works |
  | `block/2` | the function is there, and raises `"... is sandboxed"` when called |
  | `remove/2` | the function is not there: a script reads `nil` |
  | `require_from/2` | `require` works, and reads modules from these directories only |

  Each step changes the sandbox it is given, so when two name the same function
  the last one wins, except that `files/3` does not open what an earlier step
  blocked or removed. A step that is given no sandbox starts from `default/0`:
  `Sandbox.allow("os.getenv")` is `Sandbox.default() |> Sandbox.allow("os.getenv")`.

  ## Naming functions

  A string names one function, spelled the way a script spells it: `"os.time"`,
  `"print"`. An atom names a set of them:

  | Set | Functions |
  | --- | --- |
  | `:base` | `assert`, `collectgarbage`, `error`, `getmetatable`, `ipairs`, `next`, `pairs`, `pcall`, `rawequal`, `rawget`, `rawlen`, `rawset`, `select`, `setmetatable`, `tonumber`, `tostring`, `type`, `xpcall` |
  | `:string`, `:table`, `:math`, `:utf8`, `:os`, `:debug`, `:io` | the whole library |
  | `:datetime` | `os.clock`, `os.date`, `os.difftime`, `os.time`, `os.time_ms`, `os.time_us` |

  `print`, `load`, `dofile` and `require` are in no set, so opening one always
  takes its name. A list holds names, sets and other lists, so a set of your own
  is a list.

  A name that does not exist raises `ArgumentError` and suggests the closest one
  that does. So does allowing a function this library does not implement, such as
  `io.popen`. `files/1` is how a script gets the rest of `io`.

  ## Common cases

      alias Lua.Sandbox

      # Everything Lua.new/0 has, and one function more
      Lua.new(sandbox: Sandbox.allow("os.getenv"))

      # require, from one directory
      Lua.new(sandbox: Sandbox.require_from("priv/lua"))

      # Dates and times, and nothing else of os
      Lua.new(sandbox: Sandbox.block(:os) |> Sandbox.allow(:datetime))

      # A function that raises, and one that is nil
      Lua.new(sandbox: Sandbox.block("string.rep"))
      Lua.new(sandbox: Sandbox.remove("os.exit"))

      # The debug library, which can get past the protection of other values
      Lua.new(sandbox: Sandbox.allow(:debug))

      # Three libraries and nothing else, not even pairs or type
      Lua.new(sandbox: Sandbox.only([:string, :table, :math]))

      # From nothing
      Lua.new(sandbox: Sandbox.none() |> Sandbox.allow([:base, "os.time"]))

      # No restrictions
      Lua.new(sandbox: Sandbox.trusted())

  A sandbox answers questions about itself:

      iex> alias Lua.Sandbox
      iex> sandbox = Sandbox.block(:os) |> Sandbox.allow(:datetime)
      iex> Sandbox.allowed?(sandbox, "os.time")
      true
      iex> Sandbox.allowed?(sandbox, "os.setlocale")
      false
      iex> Sandbox.block("string.rep")
      #Lua.Sandbox<default, block: ["string.rep"]>

  ## Build it once

  A sandbox is a plain value, and so is a Lua state. Keep the sandbox in a module
  attribute, or better, make the state once and start every script from it. No
  script can change the value the next one starts from:

      defmodule MyApp.Scripts do
        @sandbox Lua.Sandbox.require_from("priv/lua")

        def new, do: Lua.new(sandbox: @sandbox)
      end

  `Lua.new/1` with `default/0` or `trusted/0` costs about what `Lua.new/0` does.
  Any other sandbox adds work for each function that differs from the default.

  ## What it does not cover

  A sandbox covers the standard library, and nothing else:

    * What the host adds with `Lua.set!/3` or `Lua.load_api/2` always works, also
      under a name the sandbox blocks. To block one of those, use `Lua.sandbox/2`.
    * It does not limit time or memory. See the limits in `Lua.new/1`.
    * Values that are not functions, such as `math.pi`, stay until every function
      of their library is removed.
  """

  alias Lua.VM.State
  alias Lua.VM.Table

  @libraries %{
    base:
      ~w(assert collectgarbage error getmetatable ipairs next pairs pcall rawequal rawget rawlen rawset select setmetatable tonumber tostring type xpcall),
    string:
      ~w(string.byte string.char string.find string.format string.gmatch string.gsub string.len string.lower string.match string.pack string.packsize string.rep string.reverse string.sub string.unpack string.upper),
    table: ~w(table.concat table.insert table.move table.pack table.remove table.sort table.unpack),
    math:
      ~w(math.abs math.acos math.asin math.atan math.ceil math.cos math.deg math.exp math.floor math.fmod math.log math.max math.min math.modf math.rad math.random math.randomseed math.sin math.sqrt math.tan math.tointeger math.type math.ult),
    utf8: ~w(utf8.char utf8.codepoint utf8.codes utf8.len utf8.offset),
    lfs: ~w(lfs.attributes lfs.currentdir lfs.dir lfs.mkdir lfs.rmdir),
    os:
      ~w(os.clock os.date os.difftime os.execute os.exit os.getenv os.remove os.rename os.setlocale os.time os.time_ms os.time_us os.tmpname),
    debug:
      ~w(debug.gethook debug.getinfo debug.getlocal debug.getmetatable debug.getupvalue debug.sethook debug.setlocal debug.setmetatable debug.setupvalue debug.traceback debug.upvalueid),
    io:
      ~w(io.close io.flush io.input io.lines io.open io.output io.popen io.read io.stderr io.stdin io.stdout io.tmpfile io.type io.write)
  }

  # Not `:time`: `[:os, :time]`, the spelling of a path in `Lua.sandbox/2`, would
  # then name two sets and allow all of `os`.
  @datetime ~w(os.clock os.date os.difftime os.time os.time_ms os.time_us)
  @sets Map.put(@libraries, :datetime, @datetime)
  @set_names @sets |> Map.keys() |> Enum.sort()

  # In no set: each reaches past the script itself, so a host names it.
  @single ~w(dofile file load loadfile loadstring print require)

  @names @libraries |> Map.values() |> List.flatten() |> Enum.concat(@single) |> Enum.sort()

  # Real Lua has these and this library does not. The default blocks them, which
  # gives a script a clear error; there is nothing to allow.
  @unimplemented @libraries.io ++ @libraries.lfs ++ ~w(file loadfile loadstring os.execute os.remove os.rename)

  # What a sandbox with a file system implements on top of the rest.
  @file_functions (@libraries.io -- ["io.popen"]) ++ @libraries.lfs ++ ~w(os.remove os.rename os.tmpname)

  # Not there at all without a file system, rather than there and raising.
  @absent @libraries.lfs

  # Written out, not built from the sets above: a function added to a set stays
  # blocked here until someone adds it to this list too.
  @default_allowed ~w(
    assert collectgarbage error getmetatable ipairs next pairs pcall print rawequal rawget rawlen rawset select
    setmetatable tonumber tostring type xpcall
    string.byte string.char string.find string.format string.gmatch string.gsub string.len string.lower string.match
    string.pack string.packsize string.rep string.reverse string.sub string.unpack string.upper
    table.concat table.insert table.move table.pack table.remove table.sort table.unpack
    math.abs math.acos math.asin math.atan math.ceil math.cos math.deg math.exp math.floor math.fmod math.log math.max
    math.min math.modf math.rad math.random math.randomseed math.sin math.sqrt math.tan math.tointeger math.type
    math.ult
    utf8.char utf8.codepoint utf8.codes utf8.len utf8.offset
    os.clock os.date os.difftime os.setlocale os.time os.time_ms os.time_us
    debug.getinfo debug.traceback
  )

  @default_functions Map.new(
                       @names,
                       &{&1, if(&1 in @default_allowed, do: :allow, else: if(&1 in @absent, do: :remove, else: :block))}
                     )
  @none_functions Map.new(@names, &{&1, if(&1 in @absent, do: :remove, else: :block)})
  @trusted_functions Map.new(@names, &{&1, if(&1 in @unimplemented, do: :remove, else: :allow)})

  # One function under two names, and `require` with the table it works on.
  # Changing the first changes the others, so that blocking `table.unpack` does
  # not leave the same function open as `unpack`.
  @aliases %{"table.unpack" => ["unpack"], "require" => ["package"]}
  @alias_names Map.new(for {name, others} <- @aliases, other <- others, do: {other, name})

  @enforce_keys [:functions]
  # `closed` holds the functions over a file system that the host itself took
  # away, which `files/3` leaves as they are. The default blocks them too, so
  # their status does not say who did.
  defstruct [:functions, require_paths: [], files: nil, closed: []]

  @typedoc "What scripts are given: a map of paths to contents, or a file system of `vfs`."
  @type file_system :: VFS.Mountable.t() | %{optional(String.t()) => binary()}

  @typedoc """
  Holds a status for every function, where `require` looks, the file system
  scripts work on, and which functions over it the host blocked or removed, so
  that `files/1` leaves them that way. Compare with `==`.
  """
  @type t :: %__MODULE__{
          functions: %{String.t() => :allow | :block | :remove},
          require_paths: [String.t()],
          files: nil | {term(), map()},
          closed: [String.t()]
        }

  @typedoc "A function (`\"os.time\"`), a set (`:string`), or a list of either."
  @type names :: String.t() | atom() | [names()]

  @doc "The sandbox `Lua.new/0` uses."
  @spec default() :: t()
  def default, do: %__MODULE__{functions: @default_functions}

  @doc "Every function blocked, to add to."
  @spec none() :: t()
  def none, do: %__MODULE__{functions: @none_functions}

  @doc """
  Every function this library has. Only for scripts you trust like your own code.
  """
  @spec trusted() :: t()
  def trusted, do: %__MODULE__{functions: @trusted_functions}

  @doc """
  These functions and no others. The rest raise.

  Most scripts need `:base` too: without it there is no `pairs` or `type`.

      iex> lua = Lua.new(sandbox: Lua.Sandbox.only([:base, :string]))
      iex> {[false, message], _lua} = Lua.eval!(lua, "return pcall(function() return os.time() end)")
      iex> message
      "Lua runtime error: os.time() is sandboxed"
  """
  @spec only(names()) :: t()
  def only(names), do: allow(none(), names)

  @doc """
  Makes functions work.

  Raises `ArgumentError` when it would allow nothing: for a name that does not
  exist, and for a function or library that this library does not implement.
  """
  @spec allow(t(), names()) :: t()
  def allow(sandbox \\ default(), names) do
    # A set may hold functions there is nothing behind (`os.execute` in `:os`).
    # They keep their status; naming one, or a set of nothing else, is a mistake.
    unimplemented = unimplemented_for(sandbox!(sandbox))
    sandbox = put(sandbox, resolve!(names, &implemented!(&1, &2, unimplemented)), :allow)
    # Also those of a set that there is nothing behind without a file system:
    # `allow(:os)` takes back `block(:os)` before `files/1` as after it.
    %{sandbox | closed: sandbox.closed -- resolve!(names)}
  end

  @doc """
  Makes functions raise when called. A script can still see that they exist.

      iex> lua = Lua.new(sandbox: Lua.Sandbox.block("string.rep"))
      iex> {[false, message], _lua} = Lua.eval!(lua, ~S[return pcall(string.rep, "x", 3)])
      iex> message
      "Lua runtime error: string.rep(_, _) is sandboxed"
  """
  @spec block(t(), names()) :: t()
  def block(sandbox \\ default(), names), do: close(sandbox, resolve!(names), :block)

  @doc """
  Takes functions away: a script reads `nil`, as if Lua never had them. A
  library with every function removed is `nil` itself.

      iex> lua = Lua.new(sandbox: Lua.Sandbox.remove(["os.exit", :io]))
      iex> {[exit, io], _lua} = Lua.eval!(lua, "return os.exit, io")
      iex> {exit, io}
      {nil, nil}

  To have everything blocked read `nil` instead of raising:

      iex> alias Lua.Sandbox
      iex> sandbox = Sandbox.default()
      iex> sandbox = Sandbox.remove(sandbox, Sandbox.blocked(sandbox))
      iex> Sandbox.blocked(sandbox)
      []
  """
  @spec remove(t(), names()) :: t()
  def remove(sandbox \\ default(), names), do: close(sandbox, resolve!(names), :remove)

  @doc """
  Allows `require`, reading modules from these directories and nowhere else.

      Lua.new(sandbox: Lua.Sandbox.require_from("priv/lua"))

  `require("a.b")` then reads `priv/lua/a/b.lua`. An entry with a `?` is a
  pattern and is used as it is; see `Lua.set_lua_paths/2`, which also says what a
  script can reach. A relative path is relative to the working directory at the
  time a script calls `require`. In a release, name a directory of your own
  application with `Application.app_dir/2`. Calling it again replaces the directories.
  """
  @spec require_from(t(), String.t() | [String.t()]) :: t()
  def require_from(sandbox \\ default(), paths) do
    paths = paths |> List.wrap() |> Enum.map(&pattern!/1)
    if paths == [], do: raise(ArgumentError, "require_from needs at least one directory")

    %{put(sandbox, ["require"], :allow) | require_paths: paths}
  end

  @doc """
  Gives scripts a file system, and Lua's `io` to work on it.

  The file system is a map of absolute paths to contents, for files that live in
  the Lua state, or a [`vfs`](https://hexdocs.pm/vfs) value that you build:
  `VFS.Memory.new/1`, `VFS.mount/3` for several file systems at different
  directories, or any struct of your own that implements `VFS.Mountable`. An
  application that calls `VFS` itself has to list `{:vfs, "~> 0.1.0"}` in its own
  dependencies: Mix does not warn when it is missing, and `vfs` is before 1.0, so
  a new minor version may change it. The same value can be given to anything else built on `vfs`,
  such as a shell. Nothing reaches the disk of the host unless the file system
  you give does.

      iex> alias Lua.Sandbox
      iex> lua = Lua.new(sandbox: Sandbox.files(%{"/in/name.txt" => "world"}))
      iex> {[greeting], lua} = Lua.eval!(lua, \"""
      ...> local name = io.open("/in/name.txt"):read("a")
      ...> io.open("/out/greeting.txt", "w"):write("hello ", name):close()
      ...> return io.open("/out/greeting.txt"):read("a")
      ...> \""")
      iex> greeting
      "hello world"
      iex> {:ok, written, _fs} = VFS.read_file(Lua.files(lua), "/out/greeting.txt")
      iex> written
      "hello world"

  `io.write` and `io.stderr` go where `print` goes: the host's stdout, or the
  function given as the `:stdout` of `Lua.new/1`. `io.stdin` is always at its
  end.

  It allows every `io` function but `io.popen`, and `os.remove`, `os.rename`
  and `os.tmpname`, which work on the same files. It also adds `lfs`, which is
  part of [LuaFileSystem](https://lunarmodules.github.io/luafilesystem/):

  | Function | |
  | --- | --- |
  | `lfs.dir(path)` | the names in a directory, `.` and `..` among them, from the top with no path. Returns the iterator and a directory object with `next` and `close` |
  | `lfs.attributes(path)` | a table with `mode` (`"file"` or `"directory"`), `size` and `modification` |
  | `lfs.mkdir(path)` | makes a directory in one that is there |
  | `lfs.rmdir(path)` | removes a directory with nothing in it |
  | `lfs.currentdir()` | always `"/"`, as there is no changing directory |

  `require("lfs")` gives the same table, if `require` is allowed. Without a
  file system there is no `lfs` at all. Writing a file makes the directories
  above it. The directories a script makes are limited to `:max_files`, apart
  from its files, whether it makes them with `lfs.mkdir` or by writing or moving
  a file into a directory that is not there. When there is no room for one, what
  would make it fails with `No space left on device`, and nothing is made or
  moved. Removing a directory gives its room back. `os.rename` moves files, over one
  that is there, and not directories; it copies the file and removes the old
  one, so it takes time in proportion to the size. A directory stays when the
  last file in it is removed or moved away.

  Two forks of a state give the same names from `os.tmpname`, which matters when
  both write to one file system outside the state. A deadline is looked at before
  and after a call to the file system, not during it, so one slow listing can run
  past it.

  ### Taking functions away

  What the host blocks or removes stays that way, before this call or after it:

      alias Lua.Sandbox

      # io.open raises, in both orders
      Sandbox.block("io.open") |> Sandbox.files(fs)
      Sandbox.files(fs) |> Sandbox.block("io.open")

  `files` does not allow again what `block/2` or `remove/2` named earlier, alone
  or in a set such as `:io` or `:os`. `allow/2` takes that back: it has to come
  after `files`, or name the set, as `allow(:os)` does, since an `io` function
  cannot be allowed while there are no files. The last of `block`, `remove` and
  `allow` to name a function wins. What the default sandbox closes is not named
  by the host, and `none/0` and `only/1` name nothing to close, so `files` opens
  its functions on those too. A path given to `Lua.sandbox/2` or `:sandboxed` is
  named by the host, also where the function was closed already, and `of/1` keeps
  it.

      iex> alias Lua.Sandbox
      iex> fs = %{"/a.txt" => "a"}
      iex> Sandbox.block("io.open") |> Sandbox.files(fs) |> Sandbox.allowed?("io.open")
      false
      iex> Sandbox.files(fs) |> Sandbox.block("io.open") |> Sandbox.allowed?("io.open")
      false
      iex> Sandbox.block("io.open") |> Sandbox.files(fs) |> Sandbox.allow("io.open") |> Sandbox.allowed?("io.open")
      true

  Five functions open a file by its path:
  `io.open`, `io.lines`, `io.input`, `io.output` and `io.tmpfile`. To stop
  scripts from opening files, block all of them, as blocking `io.open` alone
  leaves the others.

  The same goes for changing files: with `os.remove` blocked, `os.rename` and
  `io.open(path, "w")` can still empty or replace one. To stop scripts changing
  files, block all of `os.remove`, `os.rename`, `os.tmpname`, `lfs.mkdir`,
  `lfs.rmdir`, `io.open`, `io.output` and `io.tmpfile`, which leaves reading
  through `io.lines` and `io.input`. A read-only file system needs no blocking.

  A script should close the files it opens. One it no longer refers to stays
  open until the Lua state is garbage collected (see `Lua.gc/2`), so a loop of
  `io.open(path):read("a")` can reach `:max_open`.

  What scripts write is limited, and each limit is an option:

  | Option | Default | |
  | --- | --- | --- |
  | `:max_file_bytes` | 16 MB | the size of a file a script writes |
  | `:max_total_bytes` | 64 MB | the bytes scripts add, over the life of the state |
  | `:max_files` | 1,000 | the files scripts make |
  | `:max_open` | 256 | the files open at once |
  | `:max_path_bytes` | 1,024 | the length of a path |
  | `:max_path_depth` | 32 | the names in a path |

  What the host put in does not count, and removing a file gives its room back.

      Lua.new(sandbox: Lua.Sandbox.files(fs, max_total_bytes: 5_000_000))

      Lua.Sandbox.default()
      |> Lua.Sandbox.files(fs)
      |> Lua.Sandbox.block("io.tmpfile")

  A directory on disk has to be asked for by name, with a file system that reads
  it, so a string is refused here.

  ## When writes are saved

  What a script wrote to a file is saved when it flushes or closes the file, and
  when the evaluation ends, also by an error, a `throw`, an `exit`, the
  instruction budget or the deadline. A process that is killed cannot save: what
  was not saved yet is lost, and a file opened with `"w"` was already emptied.

  ## Open files

  A handle belongs to the script. One returned to the host says only that it is
  a file, and reads as closed when given back. Return what was read instead.

  ## A file system that fails

  A file system of your own that raises, throws or exits while a script uses it
  gives the script an input or output error. A write that cannot be saved makes
  the evaluation return an error, and the state is kept. Neither names what went
  wrong inside: see `Lua.file_error/1`.

  ## What file work costs

  Under `:max_instructions`, a script pays before the work is done:

    * a small amount for every use of a file, also one that is refused
    * for each byte of a path it names, of what it reads and writes, and of
      what is looked through for the end of a line
    * to save a file, its whole size, as it is written whole
    * for the number of files a `VFS.Memory` holds, when it writes one, or names
      a path that is not there or is a directory. Finding that out looks at all
      of them. Opening and reading a file that is there does not.

  The files the host supplies do not count toward the limits above, which hold
  what scripts add. They do make each call of a script cost more.
  """
  @spec files(file_system()) :: t()
  def files(fs), do: files(default(), fs, [])

  @doc "`files/1` on a sandbox, or with limits."
  @spec files(t(), file_system()) :: t()
  @spec files(file_system(), keyword()) :: t()
  def files(%__MODULE__{} = sandbox, fs), do: files(sandbox, fs, [])
  def files(fs, opts), do: files(default(), fs, opts)

  @doc "`files/1` on a sandbox, with limits."
  @spec files(t(), file_system(), keyword()) :: t()
  def files(sandbox, fs, opts) do
    fs = Lua.Files.Backend.from_host!(fs)
    limits = Lua.VM.Files.limits!(opts)
    sandbox = sandbox!(sandbox)
    functions = Enum.reduce(@file_functions -- sandbox.closed, sandbox.functions, &Map.replace!(&2, &1, :allow))

    %{sandbox | functions: functions, files: {fs, limits}}
  end

  @doc false
  def file_functions, do: @file_functions

  @doc """
  Whether a sandbox allows a function, or every function of a set or list.

  Functions of a set that this library does not implement are left out, as in
  `allow/2`, so `allowed?(trusted(), :os)` is true.
  """
  @spec allowed?(t(), names()) :: boolean()
  def allowed?(sandbox, names) do
    %{functions: functions} = sandbox = sandbox!(sandbox)
    unimplemented = unimplemented_for(sandbox)

    names
    |> resolve!(fn _name, named -> if(named -- unimplemented == [], do: named, else: named -- unimplemented) end)
    |> Enum.all?(&(Map.fetch!(functions, &1) == :allow))
  end

  @doc "The functions that work, sorted. This and the next two return what `allow/2` and the others take."
  @spec allowed(t()) :: [String.t()]
  def allowed(sandbox), do: with_status(sandbox, :allow)

  @doc "The functions that raise, sorted."
  @spec blocked(t()) :: [String.t()]
  def blocked(sandbox), do: with_status(sandbox, :block)

  @doc "The functions that read `nil`, sorted."
  @spec removed(t()) :: [String.t()]
  def removed(sandbox), do: with_status(sandbox, :remove)

  @doc """
  The sandbox of a Lua state, also of one made with `:sandboxed` or `:exclude`
  or changed with `Lua.sandbox/2`.

      iex> lua = Lua.new() |> Lua.sandbox([:string, :rep])
      iex> lua |> Lua.Sandbox.of() |> Lua.Sandbox.allowed?("string.rep")
      false

  It is what the host set up. What a script or `Lua.set!/3` has since put under
  a name is not part of it. Where `Lua.sandbox/2` leaves a second way to a
  function, as `[:string]` does for `("x"):rep(3)`, the function counts as allowed.
  `require_paths` are the patterns `require` uses now, also those set with
  `Lua.set_lua_paths/2`.
  """
  @spec of(Lua.t()) :: t()
  def of(%Lua{state: %State{cold: %{sandbox: {started_as, paths}, module_paths: module_paths, files: files}}}) do
    sandbox = if match?(%__MODULE__{}, started_as), do: started_as, else: trusted()
    sandbox = if files, do: %{sandbox | files: {files.fs, files.limits}}, else: sandbox

    sandbox =
      if paths == [] do
        sandbox
      else
        sandbox |> put(closed_by(sandbox, paths), :block) |> remember(named_by_host(started_as, paths))
      end

    require_paths = if allowed?(sandbox, "require"), do: String.split(module_paths, ";", trim: true), else: []
    %{sandbox | require_paths: require_paths}
  end

  def of(other), do: raise(ArgumentError, "expected a Lua state, such as Lua.new() returns, got: #{inspect(other)}")

  @doc "The named sets, and what is in each."
  @spec sets() :: %{atom() => [String.t()]}
  def sets, do: @sets

  # Every global path whose status differs between the two, for `Lua.new/1`:
  # `{path, status}`, with a library that has nothing left as `{[library], :remove}`.
  @doc false
  @spec changes(t(), t()) :: [{[String.t()], :allow | :block | :remove}]
  def changes(%__MODULE__{functions: from}, %__MODULE__{functions: to}) do
    functions =
      for {name, status} <- to,
          Map.fetch!(from, name) != status,
          name <- [name | Map.get(@aliases, name, [])] do
        {String.split(name, "."), status}
      end

    emptied =
      for {[library, _], :remove} <- functions, uniq: true, do: library

    gone =
      for library <- emptied,
          Enum.all?(to, fn {name, status} -> status == :remove or not String.starts_with?(name, library <> ".") end) do
        {[library], :remove}
      end

    functions ++ gone
  end

  # The functions that `Lua.sandbox/2` with `paths` (newest first) turned into
  # blocked ones: those a script can no longer reach, and those it read as `nil`
  # and now finds a raising function for. A function can have more than one route,
  # such as `_G`, `package.loaded` or a string value, so this blocks the paths
  # again in a new state and looks at what is left there.
  defp closed_by(sandbox, paths) do
    start = Lua.new(sandbox: sandbox)
    lua = paths |> Enum.reverse() |> Enum.reduce(start, &block_again/2)
    reachable = reachable(lua.state)

    Enum.filter(@names, fn name ->
      case sandbox.functions[name] do
        :allow -> not (is_map_key(reachable, installed(start.state, name)) and works?(name, lua.state))
        :remove -> installed(lua.state, name) != nil
        :block -> false
      end
    end)
  end

  # A path that went through a table the host itself had set is not in the new
  # state, and says nothing about the standard library.
  defp block_again(path, lua) do
    Lua.sandbox(lua, path)
  rescue
    Lua.RuntimeException -> lua
  end

  defp installed(state, name) do
    case String.split(name, ".") do
      [name] -> State.get_global(state, name)
      [library, name] -> state |> State.get_global(library) |> field(state, name)
    end
  end

  defp field({:tref, _} = table, state, name), do: State.get_table(state, table).data[name]
  # In place of a blocked library is a function, so `os.time` raises.
  defp field(other, _state, _name), do: other

  # `require` reads `package.loaded` each time it is called.
  defp works?("require", state), do: match?({:tref, _}, state |> State.get_global("package") |> field(state, "loaded"))
  defp works?(_name, _state), do: true

  # Every value a script can get to, from the globals and from a string, as map keys.
  defp reachable(state), do: walk([State.g_ref(state) | Map.values(state.metatables)], %{}, state)

  defp walk([], seen, _state), do: seen

  defp walk([value | rest], seen, state) do
    cond do
      is_map_key(seen, value) ->
        walk(rest, seen, state)

      match?({:tref, _}, value) ->
        table = State.get_table(state, value)
        walk([table.metatable | Map.values(Table.to_map(table))] ++ rest, Map.put(seen, value, true), state)

      true ->
        walk(rest, Map.put(seen, value, true), state)
    end
  end

  defp put(sandbox, names, status) do
    functions = Enum.reduce(names, sandbox!(sandbox).functions, &Map.replace!(&2, &1, status))
    paths = if functions["require"] == :allow, do: sandbox.require_paths, else: []
    %{sandbox | functions: functions, require_paths: paths}
  end

  # Blocks or removes, and remembers it for `files/3`.
  defp close(sandbox, names, status), do: sandbox |> put(names, status) |> remember(names)

  defp remember(sandbox, names) do
    closed = for name <- names, name in @file_functions, do: name
    %{sandbox | closed: Enum.sort(Enum.uniq(sandbox.closed ++ closed))}
  end

  # The file functions that the paths the host gave `Lua.sandbox/2` or
  # `:sandboxed` name, whether or not there was anything left to close: `files/3`
  # must not open them. `[:os]` names `os.remove`.
  defp named_by_host(started_as, paths) do
    # The newest come first, so what was closed by default is at the end.
    paths =
      case started_as do
        {:defaults, count} -> Enum.drop(paths, -count)
        _ -> paths
      end

    paths = Enum.map(paths, fn path -> path |> List.wrap() |> Enum.map(&to_string/1) |> from_globals() end)

    Enum.filter(@file_functions, fn name -> Enum.any?(paths, &List.starts_with?(String.split(name, "."), &1)) end)
  end

  # `_G.io.open` and `package.loaded.io.open` are other names for `io.open`.
  defp from_globals(["_G" | [_ | _] = path]), do: from_globals(path)
  defp from_globals(["package", "loaded" | [_ | _] = path]), do: from_globals(path)
  defp from_globals(path), do: path

  defp with_status(sandbox, status) do
    Enum.sort(for {name, ^status} <- sandbox!(sandbox).functions, do: name)
  end

  # `allow("os.time", "os.date")` reads like two names.
  defp sandbox!(%__MODULE__{} = sandbox), do: sandbox

  defp sandbox!(other) do
    raise ArgumentError,
          "expected a Lua.Sandbox as the first argument, got: #{inspect(other)}. Several names go in one list"
  end

  defp resolve!(names, check \\ fn _name, functions -> functions end)

  defp resolve!(names, check) when is_list(names), do: Enum.flat_map(names, &resolve!(&1, check))

  defp resolve!(name, check) when is_map_key(@sets, name), do: check.(name, Map.fetch!(@sets, name))
  defp resolve!(name, check) when is_map_key(@default_functions, name), do: check.(name, [name])
  defp resolve!(name, check) when is_map_key(@alias_names, name), do: resolve!(@alias_names[name], check)
  defp resolve!(name, _check), do: raise(ArgumentError, unknown(name))

  defp unimplemented_for(%{files: nil}), do: @unimplemented
  defp unimplemented_for(_with_files), do: @unimplemented -- @file_functions

  defp implemented!(name, functions, unimplemented) do
    case functions -- unimplemented do
      [] ->
        raise ArgumentError, "cannot allow #{inspect(name)}: " <> why_unimplemented(functions)

      functions ->
        functions
    end
  end

  defp why_unimplemented(functions) do
    if Enum.any?(functions, &(&1 in @file_functions)) do
      "it works on the files of a script, and there are none. Give the sandbox a file system " <>
        "first, with Lua.Sandbox.files/3"
    else
      "this library does not implement it, so there is nothing to allow. " <>
        "Lua.set!/3 can give scripts a function of your own under that name"
    end
  end

  # `;` separates patterns, so a directory with one in its name would open others.
  defp pattern!(path) when is_binary(path) and path != "" do
    if String.contains?(path, [";", <<0>>]) do
      raise ArgumentError, "require_from cannot use a path with a \";\" or a NUL byte in it, got: #{inspect(path)}"
    end

    if String.contains?(path, "?"), do: path, else: Path.join(path, "?.lua")
  end

  defp pattern!(other) do
    raise ArgumentError, "require_from takes directories as strings, got: #{inspect(other)}"
  end

  defp unknown(name) when is_binary(name) or is_atom(name) do
    kind = if is_atom(name), do: "set", else: "function"
    "no #{kind} named #{inspect(name)} in the Lua standard library.#{hint(to_string(name))}"
  end

  defp unknown(other) do
    "expected a function such as \"os.time\", a set such as :string, or a list of them, got: #{inspect(other)}"
  end

  # Compares with the full name and with the part after the dot, so that
  # `:getenv` finds "os.getenv", and with the sets, so that "debug" finds :debug.
  defp hint(typed) do
    sets = for set <- @set_names, do: {set, [Atom.to_string(set)]}
    functions = for name <- @names, do: {name, [name, name |> String.split(".") |> List.last()]}
    aliases = Enum.map(@alias_names, fn {other, name} -> {name, [other]} end)
    {name, _spellings} = best = Enum.max_by(functions ++ aliases ++ sets, &closeness(&1, typed))

    if closeness(best, typed) >= 0.8 do
      " Did you mean #{inspect(name)}?"
    else
      " The sets are #{Enum.map_join(@set_names, ", ", &inspect/1)}"
    end
  end

  defp closeness({_name, spellings}, typed) do
    spellings |> Enum.map(&String.jaro_distance(&1, typed)) |> Enum.max()
  end

  defimpl Inspect do
    import Inspect.Algebra

    alias Lua.Sandbox

    # The nearest starting point and what differs from it: over a hundred
    # statuses would bury the few a host set.
    def inspect(sandbox, opts) do
      {label, base} =
        Enum.min_by(
          for(
            {label, base} <- [default: Sandbox.default(), none: Sandbox.none(), trusted: Sandbox.trusted()],
            do: {label, with_files(base, sandbox)}
          ),
          fn {_label, base} -> length(differences(base, sandbox)) end
        )

      by_status = Enum.group_by(differences(base, sandbox), &elem(&1, 1), &elem(&1, 0))

      parts =
        for status <- [:allow, :block, :remove], names = by_status[status] do
          concat(["#{status}: ", to_doc(Enum.sort(names), opts)])
        end

      paths =
        if sandbox.require_paths == [],
          do: [],
          else: [concat("require_from: ", to_doc(sandbox.require_paths, opts))]

      files = if sandbox.files, do: ["files"], else: []

      container_doc("#Lua.Sandbox<", [to_string(label) | files ++ parts ++ paths], ">", opts, fn doc, _opts -> doc end)
    end

    # A file system opens `io` by itself, so what differs is counted from there.
    defp with_files(base, %{files: nil}), do: base

    defp with_files(base, _sandbox) do
      %{base | functions: Enum.reduce(Sandbox.file_functions(), base.functions, &Map.replace!(&2, &1, :allow))}
    end

    defp differences(base, sandbox) do
      for {name, status} <- sandbox.functions,
          base.functions[name] != status or name in sandbox.closed,
          do: {name, status}
    end
  end
end
