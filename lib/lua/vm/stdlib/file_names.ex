defmodule Lua.VM.Stdlib.FileNames do
  @moduledoc false

  # What works on names rather than open files: `os.remove`, `os.rename` and
  # `os.tmpname` (Lua 5.3 §6.9), and the part of LuaFileSystem that lists,
  # makes and removes directories.

  alias Lua.VM.ArgumentError
  alias Lua.VM.Files
  alias Lua.VM.RuntimeError
  alias Lua.VM.State
  alias Lua.VM.Table
  alias Lua.VM.Value

  def run("os.remove", args, state) do
    path = string!("remove", args, 1)
    done(Files.remove(state, path), path)
  end

  # As in Lua 5.3, the message of `os.rename` names no file.
  def run("os.rename", args, state) do
    done(Files.rename(state, string!("rename", args, 1), string!("rename", args, 2)), nil)
  end

  def run("os.tmpname", _args, state) do
    case Files.temp_file(state) do
      {:ok, path, state} ->
        {[path], state}

      {:error, kind, state} ->
        raise RuntimeError, value: "unable to generate a unique filename (#{Files.message(kind)})", state: state
    end
  end

  # There is no changing directory, so paths are from the top.
  def run("lfs.currentdir", _args, state), do: {["/"], state}

  def run("lfs.mkdir", args, state) do
    path = string!("mkdir", args, 1)
    done(Files.make_directory(state, path), path)
  end

  def run("lfs.rmdir", args, state) do
    path = string!("rmdir", args, 1)
    done(Files.remove_directory(state, path), path)
  end

  def run("lfs.attributes", args, state) do
    path = string!("attributes", args, 1)

    case Files.attributes(state, path) do
      {:ok, stat, state} -> attributes(state, describe(stat), Enum.at(args, 1))
      {:error, kind, state} -> {Files.failure(kind, path), state}
    end
  end

  def run("lfs.dir", args, state) do
    path = if Enum.at(args, 0), do: string!("dir", args, 1), else: "/"

    case Files.list(state, path) do
      {:ok, names, state} ->
        # A cell, so that the collector frees the names of an abandoned loop.
        {id, state} = State.alloc_cell(state, [".", ".." | names])
        cell = {:upvalue_cell, id}

        {[{:native_func, fn _args, state -> next_name(cell, Files.charge_use(state)) end}], state}

      {:error, kind, state} ->
        raise RuntimeError, value: "cannot open #{path}: #{Files.message(kind)}", state: state
    end
  end

  # As `string.gmatch` does: a missing cell is a finished listing, or, under
  # `gc: :auto`, one that only the host still held.
  defp next_name({:upvalue_cell, id}, %State{upvalue_cells: cells} = state) do
    case cells do
      %{^id => [name | rest]} -> {[name], %{state | upvalue_cells: Map.put(cells, id, rest)}}
      %{^id => []} -> {[nil], finish(state, id)}
      _missing when state.gc.auto? -> State.dangling_cell!(state)
      _finished -> {[nil], state}
    end
  end

  defp finish(%State{gc: %{auto?: true}} = state, _id), do: state
  defp finish(state, id), do: State.delete_cell(state, id)

  defp done({:ok, state}, _path), do: {[true], state}
  defp done({:error, kind, state}, path), do: {Files.failure(kind, path), state}

  defp describe(%{type: type, size: size, mtime: mtime}) do
    %{
      "mode" => mode(type),
      "size" => if(is_integer(size) and size >= 0, do: size, else: 0),
      "modification" => if(match?(%DateTime{}, mtime), do: DateTime.to_unix(mtime), else: 0)
    }
  end

  defp mode(:regular), do: "file"
  defp mode(:directory), do: "directory"
  defp mode(:symlink), do: "link"
  defp mode(_other), do: "other"

  # All of them, one by name, or all of them put in a table given.
  defp attributes(state, described, nil) do
    {table, state} = State.alloc_table(state, described)
    {[table], state}
  end

  defp attributes(state, described, {:tref, _} = table) do
    state =
      State.update_table(state, table, fn table ->
        Enum.reduce(described, table, fn {key, value}, table -> Table.put(table, key, value) end)
      end)

    {[table], state}
  end

  defp attributes(state, described, name) when is_binary(name) do
    case described do
      %{^name => value} -> {[value], state}
      _unknown -> raise ArgumentError, function_name: "attributes", arg_num: 2, details: "invalid attribute name"
    end
  end

  defp attributes(_state, _described, value),
    do: raise(ArgumentError.type_error("attributes", 2, "string", Value.type_name(value)))

  defp string!(name, args, n) do
    case Enum.at(args, n - 1) do
      value when is_binary(value) -> value
      value when is_number(value) -> Value.to_string(value)
      value -> raise ArgumentError.type_error(name, n, "string", Value.type_name(value))
    end
  end
end
