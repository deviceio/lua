defmodule Lua.TestFiles do
  @moduledoc false

  # A file system of a host's own, around another one, that misbehaves in the
  # way `kind` says:
  #
  #   * `:refusing` says it can write, and takes empty files only
  #   * `:read_only` cannot be written at all
  #   * `:ignores_range` hands back the whole file whatever range is asked for
  #   * `:endless` lists a directory without end
  #   * `:empty_chunks` streams nothing, forever
  defstruct [:kind, :files]
end

defimpl VFS.Mountable, for: Lua.TestFiles do
  use VFS.Skeleton

  alias VFS.Mountable

  def exists?(fs, path) do
    {found, files} = Mountable.exists?(fs.files, path)
    {found, %{fs | files: files}}
  end

  def stat(fs, path), do: wrap(fs, Mountable.stat(fs.files, path))

  def readdir(%{kind: :endless} = fs, _path), do: {:ok, Stream.repeatedly(fn -> "again" end), fs}
  def readdir(fs, path), do: wrap(fs, Mountable.readdir(fs.files, path))

  def stream_read(%{kind: :ignores_range} = fs, path, _opts), do: wrap(fs, Mountable.stream_read(fs.files, path, []))
  def stream_read(%{kind: :empty_chunks} = fs, _path, _opts), do: {:ok, Stream.repeatedly(fn -> "" end), fs}
  def stream_read(fs, path, opts), do: wrap(fs, Mountable.stream_read(fs.files, path, opts))

  def mkdir(fs, path, opts), do: change(fs, path, &Mountable.mkdir(&1, path, opts))
  def rm(fs, path, opts), do: change(fs, path, &Mountable.rm(&1, path, opts))

  def write_file(%{kind: :refusing}, path, content, _opts) when content != "",
    do: {:error, VFS.Error.new(:enospc, path: path)}

  def write_file(fs, path, content, opts), do: change(fs, path, &Mountable.write_file(&1, path, content, opts))

  def capabilities(%{kind: :read_only}), do: MapSet.new([:read])
  def capabilities(_fs), do: MapSet.new([:read, :write, :mkdir])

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
