defmodule Lua.Files.Backend do
  @moduledoc false

  # The only module that calls the `vfs` package. A file system is a plain
  # value: every call that succeeds hands back the one to use next, and a call
  # that fails gives a POSIX-like atom such as `:enoent`.
  #
  # A file system can be the host's own code. In the calls a script reaches,
  # whatever it raises, throws, exits with or wrongly returns comes back as
  # `{:error, %Lua.Files.BackendError{}}`.

  alias Lua.Files.BackendError
  alias VFS.Mountable

  def memory(files) when not is_map(files) or is_struct(files) do
    raise ArgumentError, "Lua.Files.memory/1 expects a map of paths to contents, got: #{inspect(files)}"
  end

  def memory(files) do
    for {path, _content} <- files, do: absolute!(path)

    reworded("Lua.Files.memory/1", fn -> VFS.Memory.new(files) end)
  end

  def mounts(table) do
    Enum.reduce(table, VFS.new(), fn {at, fs}, vfs ->
      absolute!(at)
      fs!(fs)
      reworded("Lua.Files.mounts/1", fn -> VFS.mount(vfs, at, fs) end)
    end)
  end

  @doc "The value, when it is a file system. Raises `ArgumentError` when it is not."
  def fs!(fs) do
    if fs?(fs),
      do: fs,
      else: raise(ArgumentError, "expected a file system, such as Lua.Files.memory/1 returns, got: #{inspect(fs)}")
  end

  defp absolute!("/" <> _), do: :ok
  defp absolute!(path), do: raise(ArgumentError, "paths must be absolute (start with \"/\"), got: #{inspect(path)}")

  # What `vfs` says about a mistake of the host, under our own name.
  defp reworded(name, fun) do
    fun.()
  rescue
    e in ArgumentError ->
      message = e.message |> String.replace("VFS.Memory seed", name) |> String.replace("VFS", name)
      reraise ArgumentError, message, __STACKTRACE__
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

  @doc "A whole file, for the host."
  def read_file(fs, "/" <> _ = path) do
    case VFS.read_file(fs!(fs), path) do
      {:ok, data, _fs} -> {:ok, data}
      {:error, %{kind: kind}} -> {:error, kind}
    end
  end

  def read_file(fs, path) when is_binary(path) do
    fs!(fs)
    {:error, :einval}
  end

  @doc "At most `length` bytes from `start`."
  def read(fs, path, start, length) do
    guard(:read, path, fn ->
      case VFS.stream_read(fs, path, byte_range: {start, length}, chunk_size: max(length, 1)) do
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

    %BackendError{operation: operation, path: path, kind: kind, reason: reason, stacktrace: stacktrace}
  end

  # A name that is not one step down would lead a walk in circles.
  defp name?(name), do: is_binary(name) and name not in ["", ".", ".."] and not String.contains?(name, "/")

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

  def scan_size(%VFS.Memory{tree: tree}, path, :stat) when is_map_key(tree, path), do: 0
  def scan_size(%VFS.Memory{tree: tree, dirs: dirs}, _path, _operation), do: map_size(tree) + MapSet.size(dirs)
  def scan_size(_fs, _path, _operation), do: 0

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

  # ── everything ─────────────────────────────────────────────────────────────

  @max_walk_depth 256

  @doc """
  Every regular file and what is in it. Raises when one cannot be read, or when
  the listings do not end.
  """
  def contents(fs), do: fs |> fs!() |> walk("/", 0, {%{}, Lua.VM.Limits.max_element_count()}) |> elem(0)

  defp walk(_fs, path, depth, _acc) when depth > @max_walk_depth do
    raise ArgumentError, "directories nest too deep at #{inspect(path)}"
  end

  defp walk(fs, path, depth, {files, left}) do
    {names, fs} =
      case readdir(fs, path, left) do
        {:ok, {names, _taken}, fs} -> {names, fs}
        {:error, :e2big} -> raise ArgumentError, "too many entries to read, at #{inspect(path)}"
        {:error, %BackendError{} = error} -> raise error
        {:error, kind} -> raise ArgumentError, "cannot list #{inspect(path)}: #{kind}"
      end

    Enum.reduce(names, {files, left - length(names)}, fn name, {files, left} = acc ->
      child = VFS.Path.join(path, name)

      case bang(VFS.stat(fs, child), child) do
        {:ok, %{type: :directory}, fs} -> walk(fs, child, depth + 1, acc)
        {:ok, %{type: :regular}, fs} -> {Map.put(files, child, read_file!(fs, child)), left}
        _link_or_device -> {files, left}
      end
    end)
  end

  defp read_file!(fs, path) do
    {:ok, data, _fs} = bang(VFS.read_file(fs, path), path)
    data
  end

  defp bang({:error, %{kind: kind}}, path), do: raise(ArgumentError, "cannot read #{inspect(path)}: #{kind}")
  defp bang(ok, _path), do: ok

  defp done({:ok, fs}), do: {:ok, fs!(fs)}
  defp done(error), do: error(error)

  defp error({:error, %{kind: kind}}) when is_atom(kind), do: {:error, kind}
end
