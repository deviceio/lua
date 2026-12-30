defmodule Lua.Files.Backend do
  @moduledoc false

  # Where the library calls the `vfs` package, and guards what comes back. A file system is a plain
  # value: every call that succeeds hands back the one to use next, and a call
  # that fails gives a POSIX-like atom such as `:enoent`.
  #
  # A file system can be the host's own code. In the calls a script reaches,
  # whatever it raises, throws, exits with or wrongly returns comes back as
  # `{:error, %Lua.FileError{}}`.

  alias Lua.FileError
  alias VFS.Mountable

  @doc """
  The value, when it is a file system. Raises `ArgumentError` when it is not.
  A string is refused: no directory of the host is opened by its name.
  """
  def fs!(fs) do
    if fs?(fs), do: fs, else: raise(ArgumentError, not_a_file_system(fs))
  end

  defp not_a_file_system(path) when is_binary(path) do
    "#{inspect(path)} is a string, not a file system. Scripts get no directory of the host by its name. " <>
      "For files in memory, give a map of paths to contents, or VFS.Memory.new/1"
  end

  defp not_a_file_system(other) do
    "expected a map of paths to contents, or a file system such as VFS.Memory.new/1 returns, got: #{inspect(other)}"
  end

  @doc """
  What a host gives for a file system: one, or a map of paths to contents as
  shorthand for files in memory. The shorthand is a mount table, so the host can
  mount more onto what it gets back.
  """
  def from_host!(fs) do
    if is_map(fs) and not is_struct(fs), do: VFS.mount(VFS.new(), "/", VFS.Memory.new(fs)), else: fs!(fs)
  end

  def fs?(%_{} = value), do: Mountable.impl_for(value) != nil
  def fs?(_value), do: false

  # ── paths ──────────────────────────────────────────────────────────────────

  def normalize(path), do: VFS.Path.normalize(path)
  def split(path), do: VFS.Path.split(path)
  def join(base, name), do: VFS.Path.join(base, name)
  def dirname(path), do: VFS.Path.dirname(path)

  # ── calls ──────────────────────────────────────────────────────────────────

  def stat(fs, path) do
    guard(:stat, path, fn ->
      case VFS.stat(fs, path) do
        {:ok, %{type: type, size: size, mtime: mtime}, fs} ->
          {:ok, %{type: type, size: size(size), mtime: mtime}, fs!(fs)}

        error ->
          error(error)
      end
    end)
  end

  defp size(size) when is_integer(size) and size >= 0, do: size
  defp size(_size), do: 0

  # What a backend hands back is not trusted to be the size that was asked for:
  # one that ignores the range, or lists without end, must not fill the heap.
  @max_empty_chunks 1_000

  @doc "At most `length` bytes from `start`."
  def read(fs, path, start, length), do: stream(fs, path, length, byte_range: {start, length}, chunk_size: max(length, 1))

  @doc """
  The first byte, if there is one, of a file said to be empty. No range is asked
  for, as a store may refuse one that starts at the end of a file.
  """
  def first_byte(fs, path), do: stream(fs, path, 1, chunk_size: 1)

  defp stream(fs, path, length, opts) do
    guard(:read, path, fn ->
      case VFS.stream_read(fs, path, opts) do
        {:ok, stream, fs} -> {:ok, take_bytes(stream, length), fs!(fs)}
        error -> error(error)
      end
    end)
  end

  defp take_bytes(stream, length) do
    {chunks, size, _empty} =
      Enum.reduce_while(stream, {[], 0, 0}, fn chunk, {chunks, size, empty} ->
        size = size + byte_size(chunk)
        empty = if chunk == "", do: empty + 1, else: empty
        acc = {[chunks, chunk], size, empty}
        if size >= length or empty > @max_empty_chunks, do: {:halt, acc}, else: {:cont, acc}
      end)

    chunks |> IO.iodata_to_binary() |> binary_part(0, min(size, length))
  end

  @doc "Writes a whole file. `:enoent` when a directory above it is missing."
  def write(fs, path, content), do: guard(:write, path, fn -> fs |> VFS.write_file(path, content) |> done() end)

  def rm(fs, path), do: guard(:remove, path, fn -> fs |> VFS.rm(path, recursive: false) |> done() end)

  @doc "Removes a directory the caller has seen to be empty."
  def rmdir(fs, path), do: guard(:remove, path, fn -> fs |> VFS.rm(path, recursive: true) |> done() end)

  def mkdir(fs, path), do: guard(:make_directory, path, fn -> fs |> VFS.mkdir(path, parents: true) |> done() end)

  @doc """
  The names in a directory with how many entries were taken to find them, or
  `:e2big` when there are more than `max`.
  """
  def readdir(fs, path, max) do
    guard(:list, path, fn ->
      case VFS.readdir(fs, path) do
        {:ok, names, fs} ->
          names = Enum.take(names, max + 1)

          taken = length(names)

          if taken > max,
            do: {:error, :e2big},
            else: {:ok, {Enum.filter(names, &name?/1), taken}, fs!(fs)}

        error ->
          error(error)
      end
    end)
  end

  # A name that is not one step down could lead anywhere.
  defp name?(name), do: is_binary(name) and name not in ["", ".", ".."] and not String.contains?(name, ["/", <<0>>])

  defp guard(operation, path, fun) do
    fun.()
  rescue
    e -> {:error, failed(operation, path, :error, e, __STACKTRACE__)}
  catch
    kind, reason -> {:error, failed(operation, path, kind, reason, __STACKTRACE__)}
  end

  # The arguments in a stacktrace can be a whole file, and are not kept.
  defp failed(operation, path, kind, reason, stacktrace) do
    stacktrace =
      Enum.map(stacktrace, fn
        {module, function, arguments, location} when is_list(arguments) -> {module, function, length(arguments), location}
        frame -> frame
      end)

    %FileError{operation: operation, path: path, kind: kind, reason: reason, stacktrace: stacktrace}
  end

  @doc """
  How many entries a `:stat` or a `:write` at `path` may look through. The
  memory backend of `vfs` answers "is this a directory" by looking at every
  file it holds, which a write always asks and a stat of a file that is there
  does not. Other backends are the host's own code and count as nothing.
  """
  def scan_size(%VFS{} = vfs, path, operation) do
    case owner(vfs, path) do
      {fs, inner} -> scan_size(fs, inner, operation)
      nil -> 0
    end
  end

  def scan_size(%VFS.Memory{} = memory, path, operation), do: memory_scan_size(memory, path, operation)
  def scan_size(_fs, _path, _operation), do: 0

  # VFS WORKAROUND, and the one place that reads the insides of a `vfs` struct. `VFS.Memory` does
  # not say how much it holds, so its fields are looked at until it keeps an
  # index of its directories (https://github.com/elixir-ai-tools/vfs/issues/4).
  # A version without these fields counts as nothing.
  defp memory_scan_size(%{tree: tree}, path, :stat) when is_map_key(tree, path), do: 0
  defp memory_scan_size(%{tree: tree, dirs: %MapSet{} = dirs}, _path, _operation), do: map_size(tree) + MapSet.size(dirs)
  defp memory_scan_size(_memory, _path, _operation), do: 0

  # The mounted file system that holds `path`, and the path inside it.
  defp owner(vfs, path) do
    case Enum.find(VFS.mounts(vfs), fn {at, _fs} -> under?(path, at) end) do
      {"/", fs} -> {fs, path}
      {at, fs} -> {fs, inside(path, at)}
      nil -> nil
    end
  end

  @doc "Whether a file system is mounted at `path`."
  def mounted?(%VFS{} = vfs, path) do
    case owner(vfs, path) do
      {_fs, "/"} -> true
      {fs, inner} -> mounted?(fs, inner)
      nil -> false
    end
  end

  def mounted?(_fs, _path), do: false

  # VFS WORKAROUND: there is no way to ask about one path of a mount table, so
  # the mount that holds it is found here (`owner/2`, which `scan_size/3` also
  # uses). See https://github.com/elixir-ai-tools/vfs/issues/4.
  @doc """
  Whether files can be written at `path`. With several file systems mounted, a
  `VFS` says only what all of them can do, so the one that holds the path is
  asked.
  """
  def writable?(%VFS{} = vfs, path) do
    case owner(vfs, path) do
      {fs, inner} -> writable?(fs, inner)
      nil -> true
    end
  end

  def writable?(fs, path), do: guard(:open, path, fn -> :write in Mountable.capabilities(fs) end)

  defp under?(_path, "/"), do: true
  defp under?(path, at), do: path == at or String.starts_with?(path, at <> "/")

  defp inside(path, at) do
    case String.replace_prefix(path, at, "") do
      "" -> "/"
      rest -> rest
    end
  end

  defp done({:ok, fs}), do: {:ok, fs!(fs)}
  defp done(error), do: error(error)

  defp error({:error, %{kind: kind}}) when is_atom(kind), do: {:error, kind}
end
