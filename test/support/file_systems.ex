defmodule Lua.TestFiles do
  @moduledoc false

  # A file system of a host's own, around another one, that misbehaves in the
  # way `kind` says:
  #
  #   * `:refusing` says it can write, and takes empty files only
  #   * `:read_only` cannot be written at all
  #   * `:ignores_range` hands back the whole file whatever range is asked for
  #   * `:strict_range` refuses a range that starts at or past the end of a file
  #   * `:endless` lists a directory without end
  #   * `:strict` writes a file only into a directory that was made
  #   * `:empty_chunks` streams nothing, forever
  #   * `:short_read` stops before the end of what is asked for
  #   * `:zero_size` and `:nil_size` do not know how long a file is
  #   * `:flaky` raises on looking up `/bad`, and answers a write with `:eio`
  #   * `:raising`, `:throwing`, `:exiting` and `:malformed` fail that way in the
  #     operations listed in `on`, where `:create` is the writing of an empty file
  defstruct [:kind, :files, on: [:write_file]]

  @secret "connection to db.internal.example lost"
  def secret, do: @secret

  @doc "Every file of a file system and what is in it, by path."
  def contents(fs), do: walk(fs, "/", %{})

  defp walk(fs, path, files) do
    {:ok, names, fs} = VFS.readdir(fs, path)

    Enum.reduce(names, files, fn name, files ->
      child = VFS.Path.join(path, name)

      case VFS.stat(fs, child) do
        {:ok, %{type: :directory}, fs} ->
          walk(fs, child, files)

        {:ok, %{type: :regular}, fs} ->
          {:ok, data, _fs} = VFS.read_file(fs, child)
          Map.put(files, child, data)
      end
    end)
  end

  @doc false
  def fail(:raising), do: raise(@secret)
  def fail(:throwing), do: throw({:oops, @secret})
  def fail(:exiting), do: exit({:oops, @secret})
  def fail(:malformed), do: {:oops, @secret}
end

defimpl VFS.Mountable, for: Lua.TestFiles do
  use VFS.Skeleton

  alias VFS.Mountable

  @failing [:raising, :throwing, :exiting, :malformed]

  defmacrop failing(fs, operation, do: otherwise) do
    quote do
      if unquote(fs).kind in @failing and unquote(operation) in unquote(fs).on,
        do: Lua.TestFiles.fail(unquote(fs).kind),
        else: unquote(otherwise)
    end
  end

  def exists?(fs, path) do
    {found, files} = Mountable.exists?(fs.files, path)
    {found, %{fs | files: files}}
  end

  def stat(%{kind: :flaky}, "/bad"), do: Lua.TestFiles.fail(:raising)

  def stat(%{kind: kind} = fs, path) when kind in [:zero_size, :nil_size] do
    with {:ok, stat, files} <- Mountable.stat(fs.files, path) do
      size = if kind == :zero_size, do: 0
      {:ok, if(stat.type == :regular, do: %{stat | size: size}, else: stat), %{fs | files: files}}
    end
  end

  def stat(fs, path), do: failing(fs, :stat, do: wrap(fs, Mountable.stat(fs.files, path)))

  def readdir(%{kind: :endless} = fs, _path), do: {:ok, Stream.repeatedly(fn -> "again" end), fs}
  def readdir(fs, path), do: failing(fs, :readdir, do: wrap(fs, Mountable.readdir(fs.files, path)))

  def stream_read(%{kind: :ignores_range} = fs, path, _opts), do: wrap(fs, Mountable.stream_read(fs.files, path, []))

  def stream_read(%{kind: :strict_range} = fs, path, opts) do
    {:ok, %{size: size}, _files} = Mountable.stat(fs.files, path)

    case opts[:byte_range] do
      {start, _length} when start >= size -> {:error, VFS.Error.new(:einval, path: path)}
      _within -> wrap(fs, Mountable.stream_read(fs.files, path, opts))
    end
  end

  def stream_read(%{kind: :short_read} = fs, path, opts) do
    with {:ok, stream, files} <- Mountable.stream_read(fs.files, path, opts) do
      data = stream |> Enum.to_list() |> IO.iodata_to_binary()
      {:ok, [binary_part(data, 0, min(byte_size(data), 7))], %{fs | files: files}}
    end
  end

  def stream_read(%{kind: :empty_chunks} = fs, _path, _opts), do: {:ok, Stream.repeatedly(fn -> "" end), fs}

  def stream_read(fs, path, opts),
    do: failing(fs, :stream_read, do: wrap(fs, Mountable.stream_read(fs.files, path, opts)))

  def mkdir(fs, path, opts), do: failing(fs, :mkdir, do: change(fs, path, &Mountable.mkdir(&1, path, opts)))
  def rm(fs, path, opts), do: failing(fs, :rm, do: change(fs, path, &Mountable.rm(&1, path, opts)))

  def write_file(%{kind: :refusing}, path, content, _opts) when content != "",
    do: {:error, VFS.Error.new(:enospc, path: path)}

  def write_file(%{kind: :flaky}, path, content, _opts) when content != "", do: {:error, VFS.Error.new(:eio, path: path)}

  def write_file(%{kind: :strict} = fs, path, content, opts) do
    case Mountable.stat(fs.files, VFS.Path.dirname(path)) do
      {:ok, %{type: :directory}, _files} -> change(fs, path, &Mountable.write_file(&1, path, content, opts))
      _missing -> {:error, VFS.Error.new(:enoent, path: path)}
    end
  end

  def write_file(fs, path, content, opts),
    do: failing(fs, writing(content), do: change(fs, path, &Mountable.write_file(&1, path, content, opts)))

  def capabilities(%{kind: :read_only}), do: MapSet.new([:read])
  def capabilities(fs), do: failing(fs, :capabilities, do: MapSet.new([:read, :write, :mkdir]))

  # Writing nothing is what makes or truncates a file at `open`.
  defp writing(""), do: :create
  defp writing(_content), do: :write_file

  defp change(%{kind: :read_only}, path, _fun), do: {:error, VFS.Error.new(:erofs, path: path)}

  defp change(fs, _path, fun) do
    case fun.(fs.files) do
      {:ok, files} -> {:ok, %{fs | files: files}}
      error -> error
    end
  end

  defp wrap(fs, {:ok, value, files}), do: {:ok, value, %{fs | files: files}}
  defp wrap(_fs, error), do: error
end

defmodule Lua.TestStorage do
  @moduledoc false

  # A file system whose files are outside the Lua state, as a database or an
  # object store is: what was written is there whatever becomes of the state.
  defstruct [:store]

  def new(files) do
    {:ok, store} = Agent.start_link(fn -> {VFS.Memory.new(files), []} end)
    %__MODULE__{store: store}
  end

  @doc "What is in a file now."
  def read(%{store: store}, path) do
    Agent.get(store, fn {files, _writes} ->
      {:ok, data, _files} = VFS.read_file(files, path)
      data
    end)
  end

  @doc "Every write, as `{path, content}`, oldest first."
  def writes(%{store: store}), do: Agent.get(store, fn {_files, writes} -> Enum.reverse(writes) end)
end

defimpl VFS.Mountable, for: Lua.TestStorage do
  use VFS.Skeleton

  alias VFS.Mountable

  def exists?(fs, path), do: get(fs, &{elem(Mountable.exists?(&1, path), 0), fs})
  def stat(fs, path), do: get(fs, &held(fs, Mountable.stat(&1, path)))
  def readdir(fs, path), do: get(fs, &held(fs, Mountable.readdir(&1, path)))
  def stream_read(fs, path, opts), do: get(fs, &held(fs, Mountable.stream_read(&1, path, opts)))
  def mkdir(fs, path, opts), do: change(fs, nil, &Mountable.mkdir(&1, path, opts))
  def rm(fs, path, opts), do: change(fs, nil, &Mountable.rm(&1, path, opts))

  def write_file(fs, path, content, opts),
    do: change(fs, {path, IO.iodata_to_binary(content)}, &Mountable.write_file(&1, path, content, opts))

  def capabilities(_fs), do: MapSet.new([:read, :write, :mkdir])

  defp get(%{store: store}, fun), do: Agent.get(store, fn {files, _writes} -> fun.(files) end)

  defp held(fs, {:ok, value, _files}), do: {:ok, value, fs}
  defp held(_fs, error), do: error

  defp change(%{store: store} = fs, write, fun) do
    Agent.get_and_update(store, fn {files, writes} ->
      case fun.(files) do
        {:ok, files} -> {{:ok, fs}, {files, if(write, do: [write | writes], else: writes)}}
        error -> {error, {files, writes}}
      end
    end)
  end
end
