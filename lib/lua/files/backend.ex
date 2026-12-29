defmodule Lua.Files.Backend do
  @moduledoc false

  # The only module that calls the `vfs` package. A file system is a plain
  # value: every call that succeeds hands back the one to use next, and a call
  # that fails gives a POSIX-like atom such as `:enoent`.

  alias VFS.Mountable

  def memory(files), do: VFS.Memory.new(files)

  def mounts(table) do
    Enum.reduce(table, VFS.new(), fn {at, fs}, vfs -> VFS.mount(vfs, at, fs) end)
  end

  def fs?(%_{} = value), do: Mountable.impl_for(value) != nil
  def fs?(_value), do: false

  # ── paths ──────────────────────────────────────────────────────────────────

  def normalize(path), do: VFS.Path.normalize(path)
  def split(path), do: VFS.Path.split(path)
  def join(base, name), do: VFS.Path.join(base, name)

  # ── calls ──────────────────────────────────────────────────────────────────

  def stat(fs, path) do
    case VFS.stat(fs, path) do
      {:ok, stat, fs} -> {:ok, %{type: stat.type, size: size(stat.size), mtime: stat.mtime}, fs}
      error -> error(error)
    end
  end

  defp size(size) when is_integer(size) and size >= 0, do: size
  defp size(_size), do: 0

  # What a backend hands back is not trusted to be the size that was asked for:
  # one that ignores the range, or lists without end, must not fill the heap.
  @max_empty_chunks 1_000

  @doc "A whole file, for the host."
  def read_file(fs, path) do
    case VFS.read_file(fs, path) do
      {:ok, data, _fs} -> {:ok, data}
      {:error, %{kind: kind}} -> {:error, kind}
    end
  end

  @doc "At most `length` bytes from `start`."
  def read(fs, path, start, length) do
    case VFS.stream_read(fs, path, byte_range: {start, length}, chunk_size: max(length, 1)) do
      {:ok, stream, fs} -> {:ok, take_bytes(stream, length), fs}
      error -> error(error)
    end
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

  @doc "Writes a whole file, making the directories above it that are missing."
  def write(fs, path, content) do
    case VFS.write_file(fs, path, content) do
      {:ok, fs} ->
        {:ok, fs}

      {:error, %{kind: :enoent}} ->
        with {:ok, fs} <- mkdir(fs, VFS.Path.dirname(path)) do
          fs |> VFS.write_file(path, content) |> done()
        end

      error ->
        error(error)
    end
  end

  def rm(fs, path), do: fs |> VFS.rm(path, recursive: false) |> done()
  def mkdir(fs, path), do: fs |> VFS.mkdir(path, parents: true) |> done()

  @doc "The names in a directory, or `:e2big` when there are more than `max`."
  def readdir(fs, path, max) do
    case VFS.readdir(fs, path) do
      {:ok, names, fs} ->
        names = Enum.take(names, max + 1)

        if length(names) > max,
          do: {:error, :e2big},
          else: {:ok, Enum.filter(names, &name?/1), fs}

      error ->
        error(error)
    end
  end

  # A name that is not one step down would lead a walk in circles.
  defp name?(name), do: is_binary(name) and name not in ["", ".", ".."] and not String.contains?(name, "/")

  @doc """
  How many entries one call at `path` may look through. The memory backend of
  `vfs` answers "is this a directory" by looking at every file it holds, so
  whoever asks on behalf of a script has to count that. Other backends are the
  host's own code and count as nothing.
  """
  def scan_size(%VFS{} = vfs, path) do
    case owner(vfs, path) do
      {fs, inner} -> scan_size(fs, inner)
      nil -> 0
    end
  end

  def scan_size(%VFS.Memory{tree: tree, dirs: dirs}, _path), do: map_size(tree) + MapSet.size(dirs)
  def scan_size(_fs, _path), do: 0

  # The mounted file system that holds `path`, and the path inside it.
  defp owner(vfs, path) do
    case Enum.find(VFS.mounts(vfs), fn {at, _fs} -> under?(path, at) end) do
      {"/", fs} -> {fs, path}
      {at, fs} -> {fs, inside(path, at)}
      nil -> nil
    end
  end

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

  def writable?(fs, _path), do: :write in Mountable.capabilities(fs)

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
  def contents(fs), do: fs |> walk("/", 0, {%{}, Lua.VM.Limits.max_element_count()}) |> elem(0)

  defp walk(_fs, path, depth, _acc) when depth > @max_walk_depth do
    raise ArgumentError, "directories nest too deep at #{inspect(path)}"
  end

  defp walk(fs, path, depth, {files, left}) do
    {names, fs} =
      case readdir(fs, path, left) do
        {:ok, names, fs} -> {names, fs}
        {:error, :e2big} -> raise ArgumentError, "too many entries to read, at #{inspect(path)}"
        {:error, kind} -> raise ArgumentError, "cannot list #{inspect(path)}: #{kind}"
      end

    Enum.reduce(names, {files, left - length(names)}, fn name, {files, left} = acc ->
      child = VFS.Path.join(path, name)

      case bang(VFS.stat(fs, child)) do
        {:ok, %{type: :directory}, fs} -> walk(fs, child, depth + 1, acc)
        {:ok, %{type: :regular}, fs} -> {Map.put(files, child, read_file!(fs, child)), left}
        _link_or_device -> {files, left}
      end
    end)
  end

  defp read_file!(fs, path) do
    {:ok, data, _fs} = bang(VFS.read_file(fs, path))
    data
  end

  defp bang({:error, error}), do: raise(error)
  defp bang(ok), do: ok

  defp done({:ok, fs}), do: {:ok, fs}
  defp done(error), do: error(error)

  defp error({:error, %{kind: kind}}), do: {:error, kind}
end
