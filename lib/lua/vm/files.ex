defmodule Lua.VM.Files do
  @moduledoc false

  # The file system of a state and the files a script has open in it.
  #
  # All of it is `state.cold.files`, a plain value, so two copies of a state have
  # files that are open at the same place and go their own ways from there.
  #
  # A file open for writing collects what is written and hands it to the file
  # system on `close`, `flush`, `seek`, when the same file is opened or read,
  # and at the end of the evaluation. A file that is read is looked at through a
  # window of `@chunk` bytes. A file that is changed in place (`r+`, `w+`, `a+`)
  # is held whole from its first write until it is saved, and at most one is
  # held that way, so the copies a script can make do not grow with the number
  # of files it opens.

  alias Lua.FileError
  alias Lua.Files.Backend
  alias Lua.VM.FileHandle
  alias Lua.VM.Limits
  alias Lua.VM.State
  alias Lua.VM.Stdlib

  @chunk 64 * 1024
  @max_position 0x7FFFFFFFFFFFFFFF
  # What asking the file system for anything costs, before the bytes.
  @call_units 1_000
  # And for each entry the file system may look through to answer: half an
  # instruction, about the time one comparison of paths takes.
  @entry_units 8
  # And for each open file that may be looked at, when one is saved.
  @handle_units 8
  # And for each name in a listing.
  @name_units 64
  # What any use of a file costs, also one that is refused.
  @op_units 256
  # Checking and normalizing one byte of a path, or working out why not.
  @path_byte_units 32

  @enforce_keys [:fs, :limits]
  # `handles` by userdata id. `pending` maps a path to the id of the handle with
  # something to save there (there is at most one), `whole` is the id of the one
  # that holds its file whole, and `waiting` what saving them all would add.
  # These three are kept as handles change, so no use of a file walks them all.
  # `bytes` and `files` are what scripts added, net, and `directories` the ones
  # they made and have not removed. `unsaved` is what could not
  # be saved and no script was told about. `failure` is the last
  # `Lua.FileError`.
  defstruct [
    :fs,
    :limits,
    :input,
    :output,
    :std,
    :whole,
    :failure,
    handles: %{},
    pending: %{},
    waiting: 0,
    bytes: 0,
    files: 0,
    temps: 0,
    directories: MapSet.new(),
    unsaved: [],
    copies_stay?: false
  ]

  defmodule Handle do
    @moduledoc false

    # type:  :read, :write (at the end only), :update, :stdin, :stdout, :stderr,
    #        or :gone for one whose file a script removed or renamed another over
    # pos:   the place to read or, for :update, to write
    # cursor: where an append-only file was moved to, until its next write
    # file_size: what a :write file found the file to be, when others change it
    # temp?: removed when closed
    # window, at: the part of the file at `at` on, for reading
    # out:   for :write, what the file system does not have yet, to go at `at`
    # buffer: for :update, the whole file while it has unsaved changes
    # size:  of the file with what is unsaved. saved: of the file without it
    defstruct [
      :type,
      :path,
      :buffer,
      :cursor,
      file_size: 0,
      temp?: false,
      window: "",
      at: 0,
      pos: 0,
      out: "",
      size: 0,
      saved: 0,
      append?: false,
      readable?: true
    ]
  end

  # ── setting up ─────────────────────────────────────────────────────────────

  @doc "The limits, from options. Raises `ArgumentError` on one that is not known."
  def limits!(opts) do
    limits =
      Keyword.validate!(opts,
        max_file_bytes: 16 * 1024 * 1024,
        max_total_bytes: 64 * 1024 * 1024,
        max_files: 1_000,
        max_open: 256,
        max_path_bytes: 1_024,
        max_path_depth: 32
      )

    for {name, value} <- limits, not (is_integer(value) and value >= 0) do
      raise ArgumentError, "#{inspect(name)} must be a non-negative integer, got: #{inspect(value)}"
    end

    Map.new(limits)
  end

  @doc "Gives a new state its file system and the three standard files."
  def attach(state, fs, limits) do
    state = put_in_cold(state, %__MODULE__{fs: fs, limits: limits})

    {stdin, state} = add(state, %Handle{type: :stdin})
    {stdout, state} = add(state, %Handle{type: :stdout})
    {stderr, state} = add(state, %Handle{type: :stderr})

    state = update(state, &%{&1 | std: {stdin, stdout, stderr}, input: stdin, output: stdout})
    {state.cold.files.std, state}
  end

  @doc "Puts in another file system. Open files are closed and the counts start again."
  def replace(state, fs) do
    update(state, fn files ->
      {stdin, stdout, _stderr} = files.std
      standard = for {:udref, id} <- Tuple.to_list(files.std), do: id

      %{
        files
        | fs: fs,
          handles: Map.take(files.handles, standard),
          pending: %{},
          whole: nil,
          waiting: 0,
          bytes: 0,
          files: 0,
          directories: MapSet.new(),
          unsaved: [],
          copies_stay?: false,
          failure: nil,
          input: stdin,
          output: stdout
      }
    end)
  end

  defp put_in_cold(%{cold: cold} = state, files), do: %{state | cold: %{cold | files: files}}

  defp update(state, fun), do: put_in_cold(state, fun.(state.cold.files))

  # ── handles ────────────────────────────────────────────────────────────────

  defp add(state, %Handle{} = handle) do
    {{:udref, id} = ref, state} = State.alloc_userdata(state, %FileHandle{})
    {ref, put(state, id, handle)}
  end

  @doc "The open file a value is, or `nil`."
  def fetch(%{cold: %{files: %{handles: handles}}}, {:udref, id}), do: Map.get(handles, id)
  def fetch(_state, _other), do: nil

  @doc "Whether a value is a file, open or closed."
  def file?(state, {:udref, id}), do: match?(%{^id => %FileHandle{}}, state.userdata)
  def file?(_state, _other), do: false

  def put(state, id, handle), do: update(state, &track(&1, id, handle))

  defp drop(state, id), do: update(state, &track(&1, id, nil))

  # Puts a handle in, or takes it out with `nil`, and keeps the sums right.
  defp track(files, id, new) do
    old = Map.get(files.handles, id)

    pending =
      case old do
        %{path: path} when is_map_key(files.pending, path) ->
          if files.pending[path] == id, do: Map.delete(files.pending, path), else: files.pending

        _ ->
          files.pending
      end

    pending = if pending?(new), do: Map.put(pending, new.path, id), else: pending

    whole =
      cond do
        match?(%{type: :update}, new) and pending?(new) -> id
        files.whole == id -> nil
        true -> files.whole
      end

    handles = if new, do: Map.put(files.handles, id, new), else: Map.delete(files.handles, id)

    %{files | handles: handles, pending: pending, whole: whole, waiting: files.waiting - grows(old) + grows(new)}
  end

  defp grows(handle), do: if(pending?(handle), do: max(handle.size - handle.saved, 0), else: 0)

  defp pending?(%{type: :write, out: out}), do: out != ""
  defp pending?(%{type: :update, buffer: buffer}), do: buffer != nil
  defp pending?(_handle), do: false

  @doc "Drops open files no script can reach any more. Their writes are saved first."
  def sweep(%{cold: %{files: nil}} = state), do: state

  def sweep(%{cold: %{files: %{handles: handles}}} = state) do
    case Enum.reject(Map.keys(handles), &is_map_key(state.userdata, &1)) do
      [] ->
        state

      dead ->
        {temporary, kept} = Enum.split_with(dead, &handles[&1].temp?)
        state = Enum.reduce(kept, state, &flush_quietly(&2, &1))
        state = Enum.reduce(dead, state, &drop(&2, &1))

        Enum.reduce(temporary, state, fn id, state ->
          {:ok, state} = unlimited(state, &{:ok, remove_temporary(&1, handles[id].path)})
          state
        end)
    end
  end

  @doc "The file `io.read` (`:input`) or `io.write` (`:output`) uses."
  def current(state, which), do: Map.fetch!(state.cold.files, which)

  def make_current(state, which, file), do: update(state, &Map.put(&1, which, file))

  # ── paths ──────────────────────────────────────────────────────────────────

  @doc "Charges for one use of a file. Call it before anything is looked at."
  def charge_use(state), do: Limits.charge!(state, @op_units)

  @doc "The absolute path a script means. `..` stops at `/`."
  def resolve(%{cold: %{files: %{limits: limits}}} = state, path) do
    size = byte_size(path)
    # A path that is too long is not looked at.
    looked_at = if size > limits.max_path_bytes, do: 0, else: size
    state = state |> Limits.charge!(@call_units + @path_byte_units * looked_at) |> State.check_deadline!()

    cond do
      path == "" ->
        {:error, :enoent, path, state}

      size > limits.max_path_bytes ->
        {:error, :enametoolong, inspect(binary_part(path, 0, min(32, size))) <> "...", state}

      String.contains?(path, <<0>>) or not String.valid?(path) ->
        {:error, :einval, inspect(path), state}

      true ->
        absolute = Backend.normalize("/" <> path)

        if length(Backend.split(absolute)) > limits.max_path_depth,
          do: {:error, :enametoolong, path, state},
          else: {:ok, absolute, state}
    end
  end

  # ── the file system ────────────────────────────────────────────────────────

  # One call to the file system: charged, and the deadline looked at on both
  # sides of it. `lookup` is `{:stat | :write, path}` for a call that may look
  # through the other files to find its way, or `nil`.
  defp call(state, units, lookup, fun) do
    state = state |> Limits.charge!(@call_units + units + scan_units(state, lookup)) |> State.check_deadline!()

    case fun.(state.cold.files.fs) do
      {:ok, fs} -> {:ok, state |> update(&%{&1 | fs: fs}) |> State.check_deadline!()}
      {:ok, value, fs} -> {:ok, value, state |> update(&%{&1 | fs: fs}) |> State.check_deadline!()}
      {:error, %FileError{} = failure} -> {:error, :eio, state |> record(failure) |> State.check_deadline!()}
      {:error, kind} -> {:error, kind, State.check_deadline!(state)}
    end
  end

  defp record(state, failure), do: update(state, &%{&1 | failure: failure})

  defp scan_units(_state, nil), do: 0

  defp scan_units(state, {operation, path}), do: @entry_units * Backend.scan_size(state.cold.files.fs, path, operation)

  defp walk_units(state), do: @handle_units * map_size(state.cold.files.handles)

  defp stat(state, path), do: call(state, 0, {:stat, path}, &Backend.stat(&1, path))

  # The size of the file at `path`, or `nil` when there is nothing there.
  defp size_of(state, path) do
    case stat(state, path) do
      {:ok, %{type: :regular, size: size}, state} -> {:ok, size, state}
      {:ok, %{type: :directory}, state} -> {:error, :eisdir, state}
      {:ok, _other, state} -> {:error, :eacces, state}
      {:error, :enoent, state} -> {:ok, nil, state}
      error -> error
    end
  end

  defp read_range(state, _path, _start, 0), do: {:ok, "", state}
  defp read_range(state, path, start, length), do: call(state, length, nil, &Backend.read(&1, path, start, length))

  # The whole of a file that is about to be written back. A file system whose
  # size and bytes do not agree would have part of the file saved as all of it,
  # so that is an error. One byte more is asked for, to catch a size too small.
  defp read_whole(state, path, 0) do
    case call(state, 1, nil, &Backend.first_byte(&1, path)) do
      {:ok, "", state} -> {:ok, "", state}
      {:ok, _more, state} -> {:error, :eio, state}
      error -> error
    end
  end

  defp read_whole(state, path, size) do
    case read_range(state, path, 0, size + 1) do
      {:ok, content, state} when byte_size(content) == size -> {:ok, content, state}
      {:ok, _other, state} -> {:error, :eio, state}
      error -> error
    end
  end

  # Writes a whole file, if the limits allow what it adds. Open files other than
  # `writer` see the new one.
  defp store(state, path, content, writer) do
    content = own(content)
    size = byte_size(content)

    with {:ok, old, state} <- size_of(state, path),
         more_bytes = size - (old || 0),
         more_files = if(old, do: 0, else: 1),
         {:ok, state} <- within(state, allowed(state.cold.files, size, more_bytes, more_files)),
         {:ok, state} <- write_file(state, path, content, old) do
      state = update(state, &%{&1 | bytes: max(&1.bytes + more_bytes, 0), files: &1.files + more_files})
      {:ok, refresh(state, path, size, writer)}
    end
  end

  defp within(state, :ok), do: {:ok, state}
  defp within(state, {:error, kind}), do: {:error, kind, state}
  # An answer that already has the state to go on with.
  defp within(_before, {:error, _kind, _after} = error), do: error

  # Writes a file. `old` is the size of what is there, or `nil`. A new file may
  # come with new directories, which a file system may make without saying so, so
  # they are looked for and counted before the write.
  defp write_file(state, path, content, nil) do
    with {:ok, missing, state} <- missing(state, Backend.dirname(path), []),
         {:ok, state} <- within(state, directory_room(state, missing)) do
      write_making_parents(state, path, content, missing)
    end
  end

  defp write_file(state, path, content, _old), do: write_call(state, path, content)

  # A file system says `:enoent` when it wants the directories made first.
  defp write_making_parents(state, path, content, missing) do
    case write_call(state, path, content) do
      {:ok, state} ->
        {:ok, made(state, missing)}

      {:error, :enoent, state} when missing != [] ->
        deepest = List.last(missing)

        with {:ok, state} <- call(state, 0, {:write, deepest}, &Backend.mkdir(&1, deepest)),
             do: write_call(made(state, missing), path, content)

      error ->
        error
    end
  end

  defp write_call(state, path, content),
    do: call(state, byte_size(content), {:write, path}, &Backend.write(&1, path, content))

  # The directories from `path` up that are not there, the highest first.
  defp missing(state, "/", acc), do: {:ok, acc, state}

  defp missing(state, path, acc) do
    case stat(state, path) do
      {:ok, %{type: :directory}, state} -> {:ok, acc, state}
      {:ok, _other, state} -> {:error, :enotdir, state}
      {:error, :enoent, state} -> missing(state, Backend.dirname(path), [path | acc])
      error -> error
    end
  end

  # The directories a script makes are limited to as many as its files, and
  # counted apart from them. One that was counted before is not counted again.
  defp directory_room(%{cold: %{files: %{directories: directories, limits: limits}}}, paths) do
    new = Enum.count(paths, &(not MapSet.member?(directories, &1)))

    if new > 0 and MapSet.size(directories) + new > limits.max_files, do: {:error, :enospc}, else: :ok
  end

  defp made(state, paths), do: update(state, &%{&1 | directories: Enum.into(paths, &1.directories)})

  defp refresh(state, path, size, writer) do
    Enum.reduce(state.cold.files.handles, state, fn
      {id, %{path: ^path, type: type, buffer: nil} = handle}, state when id != writer and type in [:read, :update] ->
        put(state, id, %{handle | window: "", at: 0, size: size, saved: size})

      {id, %{path: ^path, type: :write, append?: true, out: out} = handle}, state when id != writer ->
        put(state, id, %{handle | at: size, saved: size, size: size + byte_size(out)})

      {id, %{path: ^path, type: :write} = handle}, state when id != writer ->
        put(state, id, %{handle | file_size: size})

      _other, state ->
        state
    end)
  end

  defp allowed(%{limits: limits} = files, size, more_bytes, more_files) do
    cond do
      size > limits.max_file_bytes -> {:error, :efbig}
      more_bytes > 0 and files.bytes + more_bytes > limits.max_total_bytes -> {:error, :enospc}
      more_files > 0 and files.files + more_files > limits.max_files -> {:error, :enospc}
      true -> :ok
    end
  end

  # Before a write is taken: what would this file and all of them come to,
  # counting what other open files have not saved yet?
  defp room(%{cold: %{files: files}}, id, size, saved) do
    waiting = files.waiting - grows(files.handles[id])

    cond do
      size > files.limits.max_file_bytes -> {:error, :efbig}
      size > saved and files.bytes + waiting + size - saved > files.limits.max_total_bytes -> {:error, :enospc}
      true -> :ok
    end
  end

  # A small piece of a large binary keeps all of it alive, so a piece is copied
  # out before it is kept.
  defp own(binary) do
    if :binary.referenced_byte_size(binary) > 2 * byte_size(binary) + 64,
      do: :binary.copy(binary),
      else: binary
  end

  # ── open ───────────────────────────────────────────────────────────────────

  @doc """
  Forgets the last failure of the file system, as an evaluation from the host
  starts. One started by a host function, inside a script, keeps it.
  """
  def begin(%{running: false, cold: %{files: %{failure: failure} = files}} = state) when failure != nil,
    do: put_in_cold(state, %{files | failure: nil})

  def begin(state), do: state

  @doc "Opens `path`. `mode` is one of `r w a r+ w+ a+`. A failure names the path as written."
  def open(state, path, mode) do
    case resolve(state, path) do
      {:ok, absolute, state} ->
        with {:error, kind, _absolute, state} <- open_at(state, absolute, mode), do: {:error, kind, path, state}

      {:error, kind, shown, state} ->
        {:error, kind, shown, state}
    end
  end

  defp open_at(state, path, mode) do
    state = flush_path(state, path, nil)
    state = if full?(state), do: state |> Limits.charge!(walk_units(state)) |> sweep(), else: state
    # A mode that writes may look at every open file.
    state = if mode == "r", do: state, else: Limits.charge!(state, walk_units(state))

    with :ok <- if(full?(state), do: {:error, :emfile}, else: :ok),
         :ok <- changeable(state, path, mode),
         {:ok, handle, state} <- start(state, path, mode) do
      {ref, state} = add(state, handle)
      {:ok, ref, state}
    else
      {:error, kind} -> {:error, kind, path, state}
      {:error, kind, state} -> {:error, kind, path, state}
    end
  end

  # The three standard files do not count.
  defp full?(%{cold: %{files: %{handles: handles, limits: limits}}}), do: map_size(handles) - 3 >= limits.max_open

  # Refused at `open`, not at the first write.
  defp changeable(_state, _path, "r"), do: :ok

  defp changeable(state, path, _mode) do
    case Backend.writable?(state.cold.files.fs, path) do
      true -> :ok
      false -> {:error, :erofs}
      {:error, failure} -> {:error, :eio, record(state, failure)}
    end
  end

  defp start(state, path, mode) when mode in ["r", "r+"] do
    type = if mode == "r", do: :read, else: :update

    case size_of(state, path) do
      {:ok, nil, state} -> {:error, :enoent, state}
      {:ok, size, state} -> {:ok, %Handle{type: type, path: path, size: size, saved: size}, state}
      error -> error
    end
  end

  defp start(state, path, mode) when mode in ["w", "w+"] do
    type = if mode == "w", do: :write, else: :update

    with {:ok, state} <- store(state, path, "", nil), do: {:ok, %Handle{type: type, path: path}, state}
  end

  defp start(state, path, mode) when mode in ["a", "a+"] do
    type = if mode == "a", do: :write, else: :update

    with {:ok, size, state} <- size_of(state, path),
         {:ok, state} <- if(size, do: {:ok, state}, else: store(state, path, "", nil)) do
      size = size || 0
      at = if type == :write, do: size, else: 0
      {:ok, %Handle{type: type, path: path, at: at, size: size, saved: size, append?: true}, state}
    end
  end

  @doc "Marks a file to be removed when it is closed."
  def mark_temporary(state, {:udref, id}), do: put(state, id, %{state.cold.files.handles[id] | temp?: true})

  defp remove_temporary(state, path) do
    with {:ok, size, state} when is_integer(size) <- size_of(state, path),
         {:ok, state} <- call(state, 0, nil, &Backend.rm(&1, path)) do
      state |> release(size) |> keep_directory(Backend.dirname(path))
    else
      {:ok, nil, state} -> state
      {:error, _kind, state} -> state
    end
  end

  @doc "A path under `/tmp` that nothing is at."
  def temp_path(state) do
    n = state.cold.files.temps + 1
    state = update(state, &%{&1 | temps: n})
    path = "/tmp/lua_#{n}"
    %{max_path_bytes: max_bytes, max_path_depth: max_depth} = state.cold.files.limits

    # A name no script could open or remove again is not handed out.
    if byte_size(path) > max_bytes or length(Backend.split(path)) > max_depth do
      {:error, :enametoolong, path, state}
    else
      case stat(state, path) do
        {:error, :enoent, state} -> {:ok, path, state}
        {:ok, _taken, state} -> temp_path(state)
        {:error, kind, state} -> {:error, kind, path, state}
      end
    end
  end

  @doc "Makes an empty file under `/tmp`, as `os.tmpname` does, and gives its path."
  def temp_file(state) do
    with {:ok, path, state} <- temp_path(state),
         {:ok, state} <- within(state, changeable(state, path, "w")),
         {:ok, state} <- store(state, path, "", nil) do
      {:ok, path, state}
    else
      {:error, kind, _path, state} -> {:error, kind, state}
      error -> error
    end
  end

  # ── names ──────────────────────────────────────────────────────────────────

  # What removes, moves or makes a name is charged in full before it starts and
  # then runs to its end, so that a budget or a deadline cannot cut it in half.

  @doc "Removes a file, or a directory with nothing in it."
  def remove(state, path) do
    at_path(state, path, fn state, path ->
      in_one_step(state, path, 0, fn state ->
        case stat(state, path) do
          {:ok, %{type: :directory}, state} -> remove_empty(state, path)
          {:ok, %{type: type, size: size}, state} -> unlink(state, path, if(type == :regular, do: size, else: 0))
          {:error, :enoent, state} -> why_missing(state, path)
          error -> error
        end
      end)
    end)
  end

  @doc "Removes a directory with nothing in it."
  def remove_directory(state, path) do
    at_path(state, path, fn state, path ->
      in_one_step(state, path, 0, fn state ->
        case stat(state, path) do
          {:ok, %{type: :directory}, state} -> remove_empty(state, path)
          {:ok, _file, state} -> {:error, :enotdir, state}
          {:error, :enoent, state} -> why_missing(state, path)
          error -> error
        end
      end)
    end)
  end

  @doc "Makes a directory in one that is there."
  def make_directory(state, path) do
    at_path(state, path, fn state, path ->
      in_one_step(state, path, 0, fn state ->
        case stat(state, path) do
          {:ok, _taken, state} -> {:error, :eexist, state}
          {:error, :enoent, state} -> make_one(state, path)
          error -> error
        end
      end)
    end)
  end

  defp make_one(state, path) do
    with {:ok, state} <- within(state, changeable(state, path, "w")),
         {:ok, [], state} <- missing(state, Backend.dirname(path), []),
         {:ok, state} <- within(state, directory_room(state, [path])),
         {:ok, state} <- call(state, 0, {:write, path}, &Backend.mkdir(&1, path)) do
      {:ok, made(state, [path])}
    else
      {:ok, _missing, state} -> {:error, :enoent, state}
      error -> error
    end
  end

  defp unlink(state, path, size) do
    with {:ok, state} <- within(state, changeable(state, path, "w")),
         {:ok, state} <- call(state, 0, {:write, path}, &Backend.rm(&1, path)) do
      {:ok, state |> release(size) |> detach(path) |> keep_directory(Backend.dirname(path))}
    end
  end

  # In C a directory stays when the last thing in it goes. A file system may know
  # one only by its files, as `VFS.Memory` does, so it is made if it went too.
  # This makes nothing new: one a script made was counted when it was made, and
  # any other was the host's.
  defp keep_directory(state, "/"), do: state

  defp keep_directory(state, path) do
    with {:error, :enoent, state} <- stat(state, path),
         {:ok, state} <- call(state, 0, {:write, path}, &Backend.mkdir(&1, path)) do
      state
    else
      {:ok, _there, state} -> state
      {:error, _kind, state} -> state
    end
  end

  # In C a path below a file is not a directory, rather than not there.
  defp why_missing(state, path) do
    case missing(state, Backend.dirname(path), []) do
      {:error, :enotdir, state} -> {:error, :enotdir, state}
      {_outcome, _detail, state} -> {:error, :enoent, state}
    end
  end

  defp remove_empty(state, "/"), do: {:error, :eacces, state}

  defp remove_empty(state, path) do
    # Removing where a file system is mounted would only empty it.
    with {:ok, state} <- within(state, if(Backend.mounted?(state.cold.files.fs, path), do: {:error, :eacces}, else: :ok)),
         {:ok, state} <- within(state, changeable(state, path, "w")),
         {:ok, {[], 0}, state} <- call(state, 0, {:write, path}, &Backend.readdir(&1, path, 0)),
         {:ok, state} <- call(state, 0, {:write, path}, &Backend.rmdir(&1, path)) do
      state = update(state, &%{&1 | directories: MapSet.delete(&1.directories, path)})
      {:ok, keep_directory(state, Backend.dirname(path))}
    else
      {:error, :e2big, state} -> {:error, :enotempty, state}
      error -> error
    end
  end

  @doc """
  Moves a file, over another one if there is one. Directories are not moved.
  A file system has no call for this, so the file is copied and then removed.
  """
  def rename(state, from, to) do
    with {:ok, from, state} <- resolve(state, from),
         {:ok, to, state} <- resolve(state, to) do
      state = state |> flush_path(from, nil) |> flush_path(to, nil)

      case size_of(state, from) do
        {:ok, nil, state} -> why_missing(state, from)
        {:ok, _size, state} when from == to -> {:ok, state}
        {:ok, size, state} -> in_one_step(state, to, size, &move_file(&1, from, to, size))
        {:error, :eisdir, state} -> {:error, :enotsup, state}
        error -> error
      end
    else
      {:error, kind, _shown, state} -> {:error, kind, state}
    end
  end

  # VFS WORKAROUND: `vfs` 0.1.0 has no rename, so the file is copied and the
  # source removed. See https://github.com/elixir-ai-tools/vfs/issues/4.
  defp move_file(state, from, to, size) do
    with {:ok, state} <- within(state, changeable(state, from, "w")),
         {:ok, state} <- within(state, changeable(state, to, "w")),
         {:ok, state} <- within(state, fits(state, size)),
         {:ok, old, state} <- size_of(state, to),
         {:ok, content, state} <- read_whole(state, from, size),
         # The copy takes no room, as the file it is made from goes next.
         {:ok, state} <- write_file(state, to, own(content), old) do
      state = if old, do: state |> release(old) |> detach(to), else: state

      case call(state, 0, {:write, from}, &Backend.rm(&1, from)) do
        {:ok, state} ->
          {:ok, state |> retarget(from, to) |> keep_directory(Backend.dirname(from))}

        # Both are there now, and the new one counts. From here on a rename needs
        # room for a second copy, so this cannot go past the limits again.
        {:error, kind, state} ->
          {:error, kind, update(state, &%{&1 | bytes: &1.bytes + size, files: &1.files + 1, copies_stay?: true})}
      end
    end
  end

  # A rename takes no more room, unless the old file may stay where it is.
  defp fits(%{cold: %{files: files}}, size) do
    cond do
      size > files.limits.max_file_bytes -> {:error, :efbig}
      files.copies_stay? -> allowed(files, size, size, 1)
      true -> :ok
    end
  end

  @doc "What there is at a path: its type, size and time of change."
  def attributes(state, path) do
    at_path(state, path, &stat/2)
  end

  @doc "The names in a directory, in order."
  def list(state, path) do
    at_path(state, path, fn state, path ->
      # No more are taken from the file system than the budget can pay for.
      max = affordable_names(state)

      case call(state, 0, {:write, path}, &Backend.readdir(&1, path, max)) do
        {:ok, {names, taken}, state} -> {:ok, Enum.sort(names), charge_names(state, taken)}
        {:error, :e2big, state} -> {:error, :e2big, charge_names(state, max + 1)}
        error -> error
      end
    end)
  end

  defp affordable_names(%{max_instructions: :infinity}), do: Limits.max_element_count()

  defp affordable_names(%{max_instructions: max, instruction_count: tally}) do
    left = div(max(max - tally, 0) * Limits.work_per_instruction(), @name_units)
    min(left, Limits.max_element_count())
  end

  defp charge_names(state, count), do: state |> Limits.charge!(@name_units * count) |> State.check_deadline!()

  # Resolves the path and saves what is waiting to be written to it.
  defp at_path(state, path, fun) do
    case resolve(state, path) do
      {:ok, path, state} -> fun.(flush_path(state, path, nil), path)
      # The path as it may be shown, which for one that is too long is its start.
      {:error, kind, shown, state} -> {:error, kind, shown, state}
    end
  end

  # Charges for a step on a name: a few calls, each of which may look through
  # everything, one for each directory on the way, and the bytes it moves.
  defp in_one_step(state, path, bytes, fun) do
    calls = 6 + length(Backend.split(path))
    units = calls * (@call_units + scan_units(state, {:write, path})) + 2 * bytes + walk_units(state)

    state = state |> Limits.charge!(units) |> State.check_deadline!()
    unlimited(state, fun)
  end

  defp release(state, size), do: update(state, &%{&1 | bytes: max(&1.bytes - size, 0), files: max(&1.files - 1, 0)})

  # The open files on `path` have no file any more, so they can only be closed.
  defp detach(state, path), do: each_on(state, path, fn _handle -> %Handle{type: :gone} end)

  # The open files follow a file that is moved.
  defp retarget(state, from, to), do: each_on(state, from, &%{&1 | path: to, temp?: false})

  defp each_on(state, path, fun) do
    Enum.reduce(state.cold.files.handles, state, fn
      {id, %{path: ^path} = handle}, state -> put(state, id, fun.(handle))
      _other, state -> state
    end)
  end

  # ── writing ────────────────────────────────────────────────────────────────

  @doc "Writes a string to an open file."
  def write(state, id, data) do
    state = charge_use(state)

    case state.cold.files.handles[id] do
      %{type: :stdout} ->
        state = Limits.charge!(state, byte_size(data))
        {:ok, Stdlib.write_output(state, data)}

      %{type: :stderr} ->
        state = Limits.charge!(state, byte_size(data))
        {:ok, Stdlib.write_error_output(state, data)}

      %{type: type} when type in [:write, :update] and data == "" ->
        {:ok, state}

      %{type: :write, path: path} ->
        append(flush_path(state, path, id), id, data)

      %{type: :update, path: path} ->
        state |> flush_path(path, id) |> flush_updates(id) |> change(id, data)

      _not_for_writing ->
        {:error, :ebadf, state}
    end
  end

  defp append(state, id, data) do
    handle = state.cold.files.handles[id]
    size = handle.size + byte_size(data)

    case room(state, id, size, handle.saved) do
      :ok ->
        state = Limits.charge!(state, byte_size(data))
        out = if handle.out == "", do: own(data), else: handle.out <> data
        {:ok, put(state, id, %{handle | out: out, size: size, cursor: nil})}

      {:error, kind} ->
        {:error, kind, state}
    end
  end

  defp change(state, id, data) do
    handle = state.cold.files.handles[id]

    with {:ok, buffer, state} <- whole(state, handle),
         length = byte_size(buffer),
         pos = if(handle.append?, do: length, else: handle.pos),
         stop = pos + byte_size(data),
         size = max(length, stop),
         :ok <- room(state, id, size, handle.saved) do
      # Writing at the end adds to the binary. Anywhere else makes a new one.
      state = Limits.charge!(state, if(pos == length, do: byte_size(data), else: size))

      buffer =
        if pos == length do
          buffer <> data
        else
          IO.iodata_to_binary([
            binary_part(buffer, 0, min(pos, length)),
            :binary.copy(<<0>>, max(pos - length, 0)),
            data,
            binary_part(buffer, min(stop, length), max(length - stop, 0))
          ])
        end

      {:ok, put(state, id, %{handle | buffer: buffer, window: "", at: 0, pos: stop, size: size})}
    else
      {:error, kind} -> {:error, kind, state}
      error -> error
    end
  end

  # The whole of a file that is changed in place.
  defp whole(state, %{buffer: nil, size: size, path: path}) do
    if size > state.cold.files.limits.max_file_bytes,
      do: {:error, :efbig, state},
      else: read_whole(state, path, size)
  end

  defp whole(state, %{buffer: buffer}), do: {:ok, buffer, state}

  # ── saving ─────────────────────────────────────────────────────────────────

  @doc """
  Hands what was written to the file system. It is charged before anything
  moves, so a script that runs out here still has its writes to save later.
  What the file system refuses is dropped.
  """
  def flush(state, id) do
    handle = state.cold.files.handles[id]

    if pending?(handle) do
      # A save looks the file up, writes it, and tells the other open files.
      units =
        4 * @call_units + max(handle.size, handle.file_size) + scan_units(state, {:write, handle.path}) +
          walk_units(state)

      state = state |> Limits.charge!(units) |> State.check_deadline!()
      unlimited(state, &save_handle(&1, id, handle))
    else
      {:ok, state}
    end
  end

  # A save nobody asked for: a failure is kept for the end of the evaluation.
  defp flush_quietly(state, id) do
    path = state.cold.files.handles[id].path
    earlier = state.cold.files.failure

    # Set aside, so that the cause kept below is one of this save.
    case flush(update(state, &%{&1 | failure: nil}), id) do
      {:ok, state} ->
        keep_failure(state, earlier)

      {:error, kind, state} ->
        cause = if kind == :eio, do: state.cold.files.failure
        state = update(state, &%{&1 | unsaved: [{path, kind, cause} | &1.unsaved]})
        keep_failure(state, earlier)
    end
  end

  defp keep_failure(state, earlier), do: update(state, &%{&1 | failure: &1.failure || earlier})

  @doc "Saves what other files open on the same path hold, so this one sees it."
  def settle(state, id) do
    case state.cold.files.handles[id] do
      %{path: nil} -> state
      %{path: path} -> flush_path(state, path, id)
    end
  end

  defp flush_path(state, path, except) do
    case state.cold.files.pending do
      %{^path => id} when id != except -> flush_quietly(state, id)
      _ -> state
    end
  end

  defp flush_updates(state, except) do
    case state.cold.files.whole do
      id when id in [nil, except] -> state
      id -> flush_quietly(state, id)
    end
  end

  defp flush_all(state) do
    state.cold.files.pending |> Map.values() |> Enum.sort() |> Enum.reduce(state, &flush_quietly(&2, &1))
  end

  @doc """
  Saves every open file after an evaluation, also one that ran out of budget or
  time. Returns `{:error, {message, cause}, state}` when something written is
  lost, where `cause` is the `Lua.FileError` behind it, or `nil`.
  """
  def save(%{cold: %{files: nil}} = state), do: {:ok, state}

  def save(%{cold: %{files: %{pending: pending, unsaved: []}}} = state) when map_size(pending) == 0, do: {:ok, state}

  def save(state) do
    {:ok, state} = unlimited(state, &{:ok, flush_all(&1)})

    case Enum.reverse(state.cold.files.unsaved) do
      [] ->
        {:ok, state}

      unsaved ->
        lost = Enum.map_join(unsaved, ", ", fn {path, kind, _cause} -> "#{path} (#{message(kind)})" end)
        cause = Enum.find_value(unsaved, fn {_path, _kind, cause} -> cause end)
        {:error, {"could not save " <> lost, cause}, update(state, &%{&1 | unsaved: []})}
    end
  end

  # A `throw` or an `exit` holds no state, unlike an exception. The stack trace
  # takes what is needed to save to the host call: the files, and nothing else of
  # the state, as a host function that catches one sees the trace. It is behind a
  # function so that printing a trace does not print what is in the files. It goes
  # also with nothing left to save: a state further out may still hold what this
  # one has since written.
  #
  # The files go whole, not only what is not saved yet. A host function may turn
  # the throw or exit into an exception, and the script then goes on with them,
  # see `Lua.VM.ProtectedCall.adopt_carried/4`. With a file system held in memory,
  # what was written is nowhere but in that value, and there is no asking it for
  # the changes only. So a trace sent to another process costs as much as the
  # files held in memory.
  @carried :"files a script has not saved"

  @doc false
  def carry(kind, reason, stacktrace, %{running: true, cold: %{files: %{} = files}} = state) do
    case carried(stacktrace) do
      {nil, _} ->
        newer = %{
          files: files,
          userdata: Map.take(state.userdata, referred(files)),
          next_id: state.next_id,
          mark: state.cold.callback_mark
        }

        :erlang.raise(kind, reason, put_carried(stacktrace, newer))

      # The one from further in is newer.
      _ ->
        :erlang.raise(kind, reason, stacktrace)
    end
  end

  def carry(kind, reason, stacktrace, _state), do: :erlang.raise(kind, reason, stacktrace)

  # The ids of the userdata the files refer to: the open ones, and the default
  # input and output, which stay the default once closed.
  defp referred(%{handles: handles, input: {:udref, input}, output: {:udref, output}}),
    do: [input, output | Map.keys(handles)]

  @doc false
  # `state` with what `carry/4` put in a stack trace. `state` must be one the
  # stopped Lua started from. Ids are handed out in order, so two runs from one
  # state give the same ids to different objects, and what one of them made
  # would replace what the other did. A state that cannot be such a start, for
  # having handed out more ids or holding something else at one of these, is
  # returned as it was. That catches most misuse and not all of it: callers must
  # still pick the right state.
  def adopt(%{cold: cold} = state, %{files: files, userdata: userdata, next_id: next_id}) do
    if next_id >= state.next_id and Enum.all?(userdata, &fits?(&1, state.userdata)) do
      %{state | userdata: Map.merge(state.userdata, userdata), next_id: next_id, cold: %{cold | files: files}}
    else
      state
    end
  end

  defp fits?({id, value}, held), do: Map.get(held, id, value) == value

  @doc false
  # For leaving a function that was handed a state marked `mark`: what it ran
  # further in is from here on what `state` ran, see
  # `Lua.VM.ProtectedCall.adopt_carried/4`.
  def hand_out(stacktrace, %{cold: %{files: nil}}, _mark), do: stacktrace

  def hand_out(stacktrace, %{cold: %{callback_mark: outer}}, mark) do
    case carried(stacktrace) do
      {%{mark: ^mark} = newer, rest} -> put_carried(rest, %{newer | mark: outer})
      _ -> stacktrace
    end
  end

  defp put_carried(stacktrace, newer), do: [{__MODULE__, @carried, [fn -> newer end], []} | stacktrace]

  @doc false
  # What `carry/4` put in a stack trace, or `nil`, and the trace without it.
  def carried(stacktrace) do
    case Enum.split_with(stacktrace, &match?({__MODULE__, @carried, _, _}, &1)) do
      {[{_, _, [newer], _} | _], rest} -> {newer.(), rest}
      {[], rest} -> {nil, rest}
    end
  end

  # Runs `fun` with no budget and no deadline: a save is not cut in half.
  defp unlimited(state, fun) do
    %{max_instructions: max, deadline: deadline} = state

    case fun.(%{state | max_instructions: :infinity, deadline: :infinity}) do
      {:ok, state} -> {:ok, %{state | max_instructions: max, deadline: deadline}}
      {:error, kind, state} -> {:error, kind, %{state | max_instructions: max, deadline: deadline}}
    end
  end

  # What is past the place written to stays, when another file put it there.
  #
  # VFS WORKAROUND: `vfs` 0.1.0 has no append and no write at an offset, so the
  # file is read whole and written whole. See
  # https://github.com/elixir-ai-tools/vfs/issues/4.
  defp save_handle(state, id, %{type: :write, path: path, out: out} = handle) do
    result =
      with {:ok, current, state} <- size_of(state, path),
           {:ok, old, state} <- if(current, do: read_whole(state, path, current), else: {:ok, "", state}) do
        at = if handle.append?, do: byte_size(old), else: handle.at
        stop = at + byte_size(out)

        with {:ok, state} <- store(state, path, splice(old, at, out), id),
             do: {:ok, stop, max(stop, byte_size(old)), state}
      end

    case result do
      {:ok, stop, size, state} -> {:ok, put(state, id, saved_to(%{handle | out: ""}, stop, size))}
      {:error, kind, state} -> {:error, kind, discard(state, id)}
    end
  end

  defp save_handle(state, id, %{type: :update, path: path, buffer: buffer} = handle) do
    case store(state, path, buffer, id) do
      {:ok, state} ->
        {:ok, put(state, id, %{handle | buffer: nil, saved: handle.size, window: "", at: 0})}

      {:error, kind, state} ->
        {:error, kind, discard(state, id)}
    end
  end

  defp splice("", 0, data), do: data

  defp splice(old, at, data) do
    length = byte_size(old)
    stop = at + byte_size(data)

    IO.iodata_to_binary([
      binary_part(old, 0, min(at, length)),
      :binary.copy(<<0>>, max(at - length, 0)),
      data,
      binary_part(old, min(stop, length), max(length - stop, 0))
    ])
  end

  defp saved_to(handle, size, size), do: %{handle | at: size, size: size, saved: size, file_size: size}

  # No longer at the end, so from here on it is changed in place.
  defp saved_to(handle, stop, size),
    do: %{handle | type: :update, readable?: false, pos: stop, at: 0, window: "", size: size, saved: size}

  # Forgets what could not be saved, so the file can still be used.
  defp discard(state, id) do
    handle = state.cold.files.handles[id]
    at = if handle.type == :write, do: handle.at, else: 0
    put(state, id, %{handle | out: "", buffer: nil, window: "", at: at, size: handle.saved})
  end

  # ── reading ────────────────────────────────────────────────────────────────

  def readable?(%{type: type, readable?: readable?}) when type in [:read, :update], do: readable?
  def readable?(%{type: :stdin}), do: true
  def readable?(_handle), do: false

  @doc "Up to `count` bytes from the place the file is at, or `nil` at its end."
  def read_bytes(state, id, count) do
    case state.cold.files.handles[id] do
      %{type: :stdin} ->
        {:ok, nil, state}

      %{path: path} ->
        state = flush_path(state, path, id)

        with {:ok, handle, state} <- fill(state, state.cold.files.handles[id], max(count, 1)) do
          case ahead(handle) do
            {_window, _start, 0} ->
              {:ok, nil, put(state, id, handle)}

            {window, start, have} ->
              taken = min(count, have)
              state = Limits.charge!(state, taken)
              data = own(binary_part(window, start, taken))
              {:ok, data, put(state, id, %{handle | pos: handle.pos + byte_size(data)})}
          end
        end
    end
  end

  @doc "The rest of the file."
  def read_all(state, id) do
    state =
      case state.cold.files.handles[id] do
        %{type: :stdin} -> state
        %{path: path} -> flush_path(state, path, id)
      end

    handle = state.cold.files.handles[id]
    left = max(handle.size - handle.pos, 0)
    Limits.check_string_size!(left, state.max_string_bytes, state)

    with {:ok, data, state} <- read_bytes(state, id, left), do: {:ok, data || "", state}
  end

  @doc "The next line, with its newline when `keep?`, or `nil` at the end."
  def read_line(state, id, keep?) do
    case state.cold.files.handles[id] do
      %{type: :stdin} -> {:ok, nil, state}
      %{path: path} -> state |> flush_path(path, id) |> find_line(id, 0, 1, keep?)
    end
  end

  # `searched` bytes from the place have no newline. `want` doubles until one is
  # found or the file ends, and no more than that is looked through at a time,
  # also when all of the file is at hand.
  defp find_line(state, id, searched, want, keep?) do
    with {:ok, handle, state} <- fill(state, state.cold.files.handles[id], want) do
      {window, start, have} = ahead(handle)
      state = put(state, id, handle)
      seen = min(have, max(want, @chunk))

      case :binary.match(window, "\n", scope: {start + searched, seen - searched}) do
        {found, 1} ->
          length = found - start
          take_line(state, id, window, start, if(keep?, do: length + 1, else: length), length + 1)

        :nomatch when seen == have and (have < want or handle.pos + have >= handle.size) ->
          if have == 0,
            do: {:ok, nil, state},
            else: take_line(state, id, window, start, have, have)

        :nomatch ->
          state = Limits.charge!(state, seen - searched)
          # A newline left out of the result does not count against the limit.
          least = if keep?, do: seen + 1, else: seen
          Limits.check_string_size!(least, state.max_string_bytes, state)
          find_line(state, id, seen, seen * 2, keep?)
      end
    end
  end

  defp take_line(state, id, window, start, length, used) do
    state = Limits.charge!(state, used)
    Limits.check_string_size!(length, state.max_string_bytes, state)
    handle = state.cold.files.handles[id]
    {:ok, own(binary_part(window, start, length)), put(state, id, %{handle | pos: handle.pos + used})}
  end

  # What there is to read from: the binary, the offset of the place in it, and
  # how many bytes follow.
  defp ahead(%{buffer: nil, window: window, at: at, pos: pos}) do
    if pos >= at and pos < at + byte_size(window),
      do: {window, pos - at, at + byte_size(window) - pos},
      else: {window, 0, 0}
  end

  defp ahead(%{buffer: buffer, pos: pos}) do
    if pos < byte_size(buffer),
      do: {buffer, pos, byte_size(buffer) - pos},
      else: {buffer, 0, 0}
  end

  # Makes the window hold `count` bytes from `pos`, or all there are.
  defp fill(state, %{buffer: nil, pos: pos, size: size} = handle, count) do
    {window, start, have} = ahead(handle)

    if have >= count or pos + have >= size do
      {:ok, handle, state}
    else
      wanted = min(max(count - have, @chunk), size - pos - have)

      with {:ok, more, state} <- read_range(state, handle.path, pos + have, wanted) do
        window = if have == 0, do: own(more), else: binary_part(window, start, have) <> more
        {:ok, %{handle | window: window, at: pos}, state}
      end
    end
  end

  defp fill(state, handle, _count), do: {:ok, handle, state}

  # ── seek and close ─────────────────────────────────────────────────────────

  @doc "Moves the place a file is at. `whence` is `set`, `cur` or `end`."
  def seek(state, id, whence, offset) do
    case state.cold.files.handles[id] do
      %{type: type} when type in [:stdin, :stdout, :stderr] ->
        {:error, :espipe, state}

      %{type: :gone} ->
        {:error, :ebadf, state}

      %{path: path, type: type} ->
        state = flush_path(state, path, id)
        flushed = if type == :write, do: flush(state, id), else: {:ok, state}

        with {:ok, state} <- flushed do
          move(state, id, state.cold.files.handles[id], whence, offset)
        end
    end
  end

  defp move(state, id, handle, whence, offset) do
    # The end of the file. A file that only writes counts its own place in
    # `size`, and other files may have made the file longer or shorter.
    length = if handle.type == :write and not handle.append?, do: handle.file_size, else: handle.size

    from =
      case whence do
        "set" -> 0
        "end" -> length
        "cur" -> if handle.type == :write, do: handle.cursor || handle.size, else: handle.pos
      end

    pos = from + offset

    cond do
      # A position is a Lua integer.
      pos < 0 or pos > @max_position ->
        {:error, :einval, state}

      handle.type == :write and handle.append? ->
        {:ok, pos, put(state, id, %{handle | cursor: pos})}

      handle.type == :write and pos == handle.size ->
        {:ok, pos, state}

      # A file open for writing that leaves its end is changed in place.
      handle.type == :write ->
        changed = %{handle | type: :update, pos: pos, at: 0, window: "", readable?: false, size: length, saved: length}
        {:ok, pos, put(state, id, changed)}

      true ->
        {:ok, pos, put(state, id, %{handle | pos: pos})}
    end
  end

  @doc "Saves and closes a file."
  def close(state, id) do
    case state.cold.files.handles[id] do
      %{temp?: true, path: path} ->
        {:ok, state |> drop(id) |> remove_temporary(path)}

      _handle ->
        case flush(state, id) do
          {:ok, state} -> {:ok, drop(state, id)}
          {:error, kind, state} -> {:error, kind, drop(state, id)}
        end
    end
  end

  # ── messages ───────────────────────────────────────────────────────────────

  defp errno(:e2big), do: {7, "Too many entries"}
  defp errno(:enoent), do: {2, "No such file or directory"}
  defp errno(:ebadf), do: {9, "Bad file descriptor"}
  defp errno(:eacces), do: {13, "Permission denied"}
  defp errno(:eexist), do: {17, "File exists"}
  defp errno(:exdev), do: {18, "Invalid cross-device link"}
  defp errno(:enotdir), do: {20, "Not a directory"}
  defp errno(:eisdir), do: {21, "Is a directory"}
  defp errno(:einval), do: {22, "Invalid argument"}
  defp errno(:emfile), do: {24, "Too many open files (close the ones you are done with)"}
  defp errno(:efbig), do: {27, "File too large"}
  defp errno(:enospc), do: {28, "No space left on device"}
  defp errno(:espipe), do: {29, "Illegal seek"}
  defp errno(:erofs), do: {30, "Read-only file system"}
  defp errno(:enametoolong), do: {36, "File name too long"}
  defp errno(:enotempty), do: {39, "Directory not empty"}
  defp errno(:eloop), do: {40, "Too many levels of symbolic links"}
  defp errno(:enotsup), do: {95, "Operation not supported"}
  defp errno(_other), do: {5, "Input/output error"}

  @doc "The words for a kind of failure."
  def message(kind), do: kind |> errno() |> elem(1)

  @doc "What Lua gives for a failure: `nil`, a message, and the error number."
  def failure(kind, path \\ nil) do
    {number, message} = errno(kind)
    [nil, if(path, do: "#{path}: #{message}", else: message), number]
  end
end
