defmodule Lua.Files do
  @moduledoc """
  File systems to give a script with `Lua.Sandbox.files/3`.

  A file system is a plain value, held by the Lua state. Nothing here touches
  the disk of the host.

      fs = Lua.Files.memory(%{"/notes.txt" => "buy milk\\n"})
      lua = Lua.new(sandbox: Lua.Sandbox.files(fs))

      {_, lua} =
        Lua.eval!(lua, ~S[
          local f = io.open("/notes.txt", "a")
          f:write("call Ada\\n")
          f:close()
        ])

      Lua.Files.read(Lua.files(lua), "/notes.txt")
      #=> {:ok, "buy milk\\ncall Ada\\n"}

  ## Open files

  A script should close what it opens. `:max_open` of `Lua.Sandbox.files/3`
  counts the files not closed yet, and one the script no longer refers to is
  given back only when the Lua state is garbage collected, which `Lua.new/1`
  leaves to the host unless it is given `gc: :auto`.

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
    * for the number of files held in memory, when it writes one, or names a
      path that is not there or is a directory. Finding that out looks at all
      of them. Opening and reading a file that is there does not.

  The files the host supplies do not count toward the limits of
  `Lua.Sandbox.files/3`, which hold what scripts add. They do make each call of
  a script cost more.
  """

  alias Lua.Files.Backend

  @typedoc "A file system, such as `memory/1` or `mounts/1` returns."
  @type t :: struct()

  @doc false
  # A file system, or a map of paths to contents as shorthand for one in memory.
  # A string is refused: no directory of the host is opened by its name.
  def file_system!(fs) do
    cond do
      Backend.fs?(fs) -> fs
      is_map(fs) and not is_struct(fs) -> memory(fs)
      true -> raise ArgumentError, not_a_file_system(fs)
    end
  end

  defp not_a_file_system(path) when is_binary(path) do
    "#{inspect(path)} is a string, not a file system. Scripts get no directory of the host by its name. " <>
      "For files in memory, give Lua.Files.memory/1 or a map of paths to contents"
  end

  defp not_a_file_system(other) do
    "expected a file system, such as Lua.Files.memory/1 returns, or a map of paths to contents, got: #{inspect(other)}"
  end

  @doc """
  Files held in memory, from a map of absolute path to content.

      Lua.Files.memory(%{"/config/name.txt" => "Ada"})
  """
  @spec memory(%{optional(String.t()) => binary()}) :: t()
  def memory(files \\ %{}), do: Backend.memory(files)

  @doc """
  Several file systems, each at its own path.

      Lua.Files.mounts(%{
        "/" => Lua.Files.memory(),
        "/data" => Lua.Files.memory(%{"/prices.csv" => "apple,1\\n"})
      })
  """
  @spec mounts(%{optional(String.t()) => t()}) :: t()
  def mounts(table), do: Backend.mounts(table)

  @doc """
  The content of one file.

      iex> Lua.Files.read(Lua.Files.memory(%{"/a.txt" => "hi"}), "/a.txt")
      {:ok, "hi"}

      iex> Lua.Files.read(Lua.Files.memory(), "/a.txt")
      {:error, :enoent}

  A failure is a POSIX name, such as `:enoent` or `:eisdir`.
  """
  @spec read(t(), String.t()) :: {:ok, binary()} | {:error, atom()}
  def read(fs, path), do: Backend.read_file(fs, path)

  @doc """
  Every file and its content, as a map by path.

  Reads all of them, so use it on file systems that are small enough to hold.
  """
  @spec contents(t()) :: %{optional(String.t()) => binary()}
  def contents(fs), do: Backend.contents(fs)

  @doc """
  What changed from one file system to another, by path. Handy to see what a
  script did:

      before = Lua.files(lua)
      {_, lua} = Lua.eval!(lua, script)
      Lua.Files.diff(before, Lua.files(lua))
      #=> %{added: %{"/report.txt" => "ok"}, changed: %{}, removed: []}

  Directories alone are not listed, and both file systems are read whole.
  """
  @spec diff(t(), t()) :: %{added: map(), changed: map(), removed: [String.t()]}
  def diff(before, later) do
    {old, new} = {contents(before), contents(later)}

    %{
      added: Map.drop(new, Map.keys(old)),
      changed: for({path, data} <- new, is_map_key(old, path), old[path] != data, into: %{}, do: {path, data}),
      removed: Enum.sort(Map.keys(old) -- Map.keys(new))
    }
  end
end
