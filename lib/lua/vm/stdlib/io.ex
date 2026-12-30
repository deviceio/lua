defmodule Lua.VM.Stdlib.Io do
  @moduledoc false

  # `io` over the file system of a state, as in Lua 5.3 §6.8. It is installed
  # only for a sandbox built with `Lua.Sandbox.files/3`.

  import Lua.VM.Special, only: [is_lua_number: 1]

  alias Lua.Sandbox
  alias Lua.VM.ArgumentError
  alias Lua.VM.Files
  alias Lua.VM.Limits
  alias Lua.VM.RuntimeError
  alias Lua.VM.State
  alias Lua.VM.Stdlib.FileNames
  alias Lua.VM.Table
  alias Lua.VM.Value

  @methods ~w(close flush lines read seek setvbuf write)

  # What a Lua integer can hold.
  @min_integer -0x8000000000000000
  @max_integer 0x7FFFFFFFFFFFFFFF

  @doc false
  def docs do
    formats = ~s(Formats are "n", "l", "L", "a" or a byte count.)

    [
      {"io.close", "[file]", "Closes a file, or the default output file.", fs: true},
      {"io.flush", "", "Writes out what is buffered for the default output file.", fs: true},
      {"io.input", "[file]", "Sets the default input file, from a name or a file, and returns it.", fs: true},
      {"io.lines", "[filename, ...]", "Returns an iterator over the lines of a file. " <> formats, fs: true,
       limits: "the file limits of the file system"},
      {"io.open", "filename [, mode]", "Opens a file of the state's file system, or returns nil and a message.", fs: true,
       limits: "the file limits of the file system"},
      {"io.output", "[file]", "Sets the default output file, from a name or a file, and returns it.", fs: true},
      {"io.popen", "prog [, mode]", "Runs a program and returns a file to read or write it.", missing: true},
      {"io.read", "...", "Reads from the default input file. " <> formats, fs: true,
       limits: "the file limits of the file system"},
      {"io.stderr", nil, "The standard error file.", fs: true},
      {"io.stdin", nil, "The standard input file.", fs: true},
      {"io.stdout", nil, "The standard output file.", fs: true},
      {"io.tmpfile", "", "Returns a new temporary file, open to read and write.", fs: true},
      {"io.type", "obj", ~s(Returns "file", "closed file", or nil if obj is not a file.), fs: true},
      {"io.write", "...", "Writes strings and numbers to the default output file.", fs: true,
       limits: "the file limits of the file system"},
      {"file:close", "", "Closes the file.", fs: true},
      {"file:flush", "", "Writes out what is buffered for the file.", fs: true},
      {"file:lines", "...", "Returns an iterator that reads the file. " <> formats, fs: true},
      {"file:read", "...", "Reads from the file. " <> formats, fs: true,
       limits: "the file limits of the file system; a number is at most 199 characters"},
      {"file:seek", "[whence [, offset]]", ~s(Moves to a position, from "set", "cur" or "end", and returns it.),
       fs: true},
      {"file:setvbuf", "mode [, size]", "Sets the buffering mode of the file.", fs: true,
       partial: "It changes nothing and returns true."},
      {"file:write", "...", "Writes strings and numbers to the file and returns the file.", fs: true,
       limits: "the file limits of the file system"}
    ]
  end

  @doc "Puts the file system of a sandbox in a new state, and the functions that use it."
  def attach(state, %Sandbox{files: nil}), do: state

  def attach(state, %Sandbox{files: {fs, limits}} = sandbox) do
    {{stdin, stdout, stderr}, state} = Files.attach(state, fs, limits)

    {methods, state} = State.alloc_table(state, for(name <- @methods, into: %{}, do: {name, native("file:" <> name)}))
    {mt, state} = State.alloc_table(state, %{"__index" => methods, "__name" => "FILE*"})
    state = %{state | metatables: Map.put(state.metatables, "FILE*", mt)}

    standard = %{"io.stdin" => stdin, "io.stdout" => stdout, "io.stderr" => stderr}

    state =
      for name <- Sandbox.file_functions(), Map.get(sandbox.functions, name) == :allow, reduce: state do
        state ->
          [library, key] = String.split(name, ".")
          put_function(state, library, key, Map.get(standard, name) || native(name))
      end

    loaded(state, "lfs")
  end

  @doc false
  # The value `attach/2` puts under a name, which the docs compare a state with.
  def reference(name), do: native(name)

  # So that `require` gives the library too.
  defp loaded(state, library) do
    with {:tref, _} = table <- State.get_global(state, library),
         {:tref, _} = package <- State.get_global(state, "package"),
         {:tref, _} = loaded <- State.get_table(state, package).data["loaded"] do
      State.update_table(state, loaded, &Table.put(&1, library, table))
    else
      _not_there -> state
    end
  end

  defp put_function(state, library, key, value) do
    case State.get_global(state, library) do
      {:tref, _} = table ->
        State.update_table(state, table, &Table.put(&1, key, value))

      _removed ->
        {table, state} = State.alloc_table(state, %{key => value})
        State.set_global(state, library, table)
    end
  end

  # Every use is charged before anything is looked at, also one that is refused.
  defp native("io." <> _ = name), do: charged(fn args, state -> run(name, args, state) end)
  defp native("file:" <> _ = name), do: charged(fn args, state -> run(name, args, state) end)
  defp native(name), do: charged(fn args, state -> FileNames.run(name, args, state) end)

  defp charged(fun), do: {:native_func, fn args, state -> fun.(args, Files.charge_use(state)) end}

  @doc "What `tostring` gives for a file."
  def describe({:udref, id} = file, state) do
    if Files.fetch(state, file),
      do: "file (0x" <> String.pad_leading(Integer.to_string(id, 16), 14, "0") <> ")",
      else: "file (closed)"
  end

  # ── io ─────────────────────────────────────────────────────────────────────

  defp run("io.open", args, state) do
    path = string!("open", args, 1)
    mode = if Enum.at(args, 1), do: string!("open", args, 2), else: "r"

    if !Regex.match?(~r/\A[rwa]\+?b?\z/, mode) do
      raise ArgumentError, function_name: "open", arg_num: 2, details: "invalid mode"
    end

    case Files.open(state, path, String.trim_trailing(mode, "b")) do
      {:ok, file, state} -> {[file], state}
      {:error, kind, path, state} -> {Files.failure(kind, path), state}
    end
  end

  defp run("io.close", args, state) when args in [[], [nil]], do: close(state, Files.current(state, :output))
  defp run("io.close", [file | _], state), do: close(state, open!("close", file, state))
  defp run("io.read", args, state), do: read(state, default!(state, :input), args)
  defp run("io.write", args, state), do: write(state, default!(state, :output), args)
  defp run("io.flush", _args, state), do: flush(state, default!(state, :output))
  defp run("io.input", args, state), do: default(state, :input, "r", args)
  defp run("io.output", args, state), do: default(state, :output, "w", args)

  defp run("io.type", [], _state), do: raise(ArgumentError.value_expected("type", 1))

  defp run("io.type", [value | _], state) do
    cond do
      not Files.file?(state, value) -> {[nil], state}
      Files.fetch(state, value) -> {["file"], state}
      true -> {["closed file"], state}
    end
  end

  defp run("io.tmpfile", _args, state) do
    with {:ok, path, state} <- Files.temp_path(state),
         {:ok, file, state} <- Files.open(state, path, "w+") do
      {[file], Files.mark_temporary(state, file)}
    else
      {:error, kind, path, state} -> {Files.failure(kind, path), state}
    end
  end

  defp run("io.lines", args, state) when args in [[], [nil]] do
    {[lines(default!(state, :input), [], false)], state}
  end

  defp run("io.lines", [nil | formats], state), do: {[lines(default!(state, :input), formats, false)], state}

  defp run("io.lines", [_ | formats] = args, state) do
    case Files.open(state, string!("lines", args, 1), "r") do
      {:ok, file, state} -> {[lines(file, formats, true)], state}
      {:error, kind, path, state} -> cannot_open!(state, kind, path)
    end
  end

  # ── files ──────────────────────────────────────────────────────────────────

  defp run("file:" <> name, args, state) do
    file = open!(name, List.first(args), state)
    method(name, file, Enum.drop(args, 1), state)
  end

  defp method("close", file, _args, state), do: close(state, file)
  defp method("flush", file, _args, state), do: flush(state, file)
  defp method("read", file, args, state), do: read(state, file, args)
  defp method("write", file, args, state), do: write(state, file, args)
  defp method("lines", file, args, state), do: {[lines(file, args, false)], state}
  defp method("setvbuf", _file, _args, state), do: {[true], state}

  defp method("seek", {:udref, id}, args, state) do
    whence = Enum.at(args, 0) || "cur"
    offset = Enum.at(args, 1) || 0

    if whence not in ["set", "cur", "end"] do
      raise ArgumentError, function_name: "seek", arg_num: 1, details: "invalid option"
    end

    case integer(offset) do
      {:ok, offset} when offset >= @min_integer and offset <= @max_integer ->
        case Files.seek(state, id, whence, offset) do
          {:ok, position, state} -> {[position], state}
          {:error, kind, state} -> {Files.failure(kind), state}
        end

      _ ->
        if numeral?(offset) do
          raise ArgumentError, function_name: "seek", arg_num: 2, details: "number has no integer representation"
        end

        raise ArgumentError.type_error("seek", 2, "number", Value.type_name(offset))
    end
  end

  defp numeral?(value) when is_lua_number(value), do: true
  defp numeral?(value) when is_binary(value) and byte_size(value) <= 200, do: Value.parse_number(value) != nil
  defp numeral?(_value), do: false

  defp close(state, {:udref, id} = file) do
    case Files.fetch(state, file) do
      nil ->
        closed!(state)

      %{type: type} when type in [:stdin, :stdout] ->
        {[nil, "cannot close standard file", -1], state}

      _file ->
        case Files.close(state, id) do
          {:ok, state} -> {[true], state}
          {:error, kind, state} -> {Files.failure(kind), state}
        end
    end
  end

  defp flush(state, {:udref, id}) do
    case Files.flush(state, id) do
      {:ok, state} -> {[true], state}
      {:error, kind, state} -> {Files.failure(kind), state}
    end
  end

  # A bad argument is raised with the state as it is, so what the ones before it
  # did is kept by a `pcall`.
  defp write(state, {:udref, id} = file, args) do
    args
    |> Enum.with_index(1)
    |> Enum.reduce_while({[file], state}, fn {value, n}, {_, state} ->
      if !(is_binary(value) or is_lua_number(value)) do
        raise %{ArgumentError.type_error("write", n, "string", Value.type_name(value)) | state: state}
      end

      case Files.write(state, id, Value.to_string(value)) do
        {:ok, state} -> {:cont, {[file], state}}
        {:error, kind, state} -> {:halt, {Files.failure(kind), state}}
      end
    end)
  end

  defp read(state, file, []), do: read(state, file, ["l"])

  defp read(state, {:udref, id} = file, formats) do
    if Files.readable?(Files.fetch(state, file)) do
      read_each(state, id, formats, 1, [])
    else
      {Files.failure(:ebadf), state}
    end
  end

  # Stops at the first format that finds nothing.
  defp read_each(state, _id, [], _n, acc), do: {Enum.reverse(acc), state}

  defp read_each(state, id, [format | rest], n, acc) do
    case read_one(Files.charge_use(state), id, format, n) do
      {:ok, nil, state} -> {Enum.reverse([nil | acc]), state}
      {:ok, value, state} -> read_each(state, id, rest, n + 1, [value | acc])
      {:error, kind, state} -> {Files.failure(kind), state}
    end
  end

  defp read_one(state, id, count, n) when is_float(count) and count == trunc(count),
    do: read_one(state, id, trunc(count), n)

  defp read_one(state, id, count, _n) when is_integer(count) and count >= 0 do
    state = Files.settle(state, id)
    %{size: size, pos: pos} = state.cold.files.handles[id]
    Limits.check_string_size!(min(count, max(size - pos, 0)), state.max_string_bytes, state)
    Files.read_bytes(state, id, count)
  end

  defp read_one(state, id, format, n) when is_binary(format) do
    case format do
      "*" <> rest -> read_format(state, id, rest, n)
      _ -> read_format(state, id, format, n)
    end
  end

  defp read_one(state, _id, _format, n), do: invalid_format!(state, n)

  defp read_format(state, id, "l" <> _, _n), do: Files.read_line(state, id, false)
  defp read_format(state, id, "L" <> _, _n), do: Files.read_line(state, id, true)
  defp read_format(state, id, "a" <> _, _n), do: Files.read_all(state, id)
  defp read_format(state, id, "n" <> _, _n), do: read_number(state, id)
  defp read_format(state, _id, _format, n), do: invalid_format!(state, n)

  defp invalid_format!(state, n) do
    raise ArgumentError, function_name: "read", arg_num: n, details: "invalid format", state: state
  end

  # Takes what could be the start of a numeral, then asks whether it is one.
  # Real Lua reads at most 200 characters of a numeral, too, after any spaces.
  defp read_number(state, id) do
    with {:ok, state} <- skip_spaces(state, id),
         %{pos: pos} = state.cold.files.handles[id],
         {:ok, data, state} <- Files.read_bytes(state, id, 200) do
      numeral =
        ~r/\A[+-]?(?:0[xX](?:(?:[0-9a-fA-F]+\.?[0-9a-fA-F]*|\.[0-9a-fA-F]+)(?:[pP][+-]?[0-9]*)?|\.?)|(?:[0-9]+\.?[0-9]*|\.[0-9]+)(?:[eE][+-]?[0-9]*)?|\.?)/

      [taken] = Regex.run(numeral, data || "") || [""]
      number = if byte_size(taken) < 200, do: Value.parse_number(taken)
      {:ok, number, move_to(state, id, pos + byte_size(taken))}
    end
  end

  defp skip_spaces(state, id) do
    %{pos: pos} = state.cold.files.handles[id]

    with {:ok, data, state} <- Files.read_bytes(state, id, 200) do
      data = data || ""
      spaces = byte_size(data) - byte_size(String.replace(data, ~r/\A[ \t\n\v\f\r]+/, ""))
      state = move_to(state, id, pos + spaces)

      if spaces > 0 and spaces == byte_size(data), do: skip_spaces(state, id), else: {:ok, state}
    end
  end

  defp move_to(state, id, pos), do: Files.put(state, id, %{state.cold.files.handles[id] | pos: pos})

  defp lines({:udref, id} = file, formats, close?) do
    {:native_func,
     fn _args, state ->
       state = Files.charge_use(state)

       if !Files.fetch(state, file),
         do: raise(RuntimeError, value: "file is already closed", position: :caller, state: state)

       case read(state, file, formats) do
         {[nil, message, _number], state} when is_binary(message) ->
           raise RuntimeError, value: message, position: :caller, state: state

         {[nil | _], state} when close? ->
           case Files.close(state, id) do
             {:ok, state} -> {[nil], state}
             {:error, kind, state} -> raise RuntimeError, value: Files.message(kind), position: :caller, state: state
           end

         read ->
           read
       end
     end}
  end

  # The integer a value stands for, as Lua converts an argument.
  defp integer(value) when is_integer(value), do: {:ok, value}
  defp integer(value) when is_float(value) and value == trunc(value), do: {:ok, trunc(value)}

  # A numeral longer than this is not read, as parsing a very long one is slow.
  defp integer(value) when is_binary(value) and byte_size(value) <= 200 do
    case Value.parse_number(value) do
      nil -> :error
      number -> integer(number)
    end
  end

  defp integer(_value), do: :error

  # ── arguments ──────────────────────────────────────────────────────────────

  # `io.input` and `io.output`: with nothing, the current file; with a name, the
  # file opened; with a file, that one.
  defp default(state, which, _mode, args) when args in [[], [nil]], do: {[Files.current(state, which)], state}

  defp default(state, which, mode, [path | _]) when is_binary(path) do
    case Files.open(state, path, mode) do
      {:ok, file, state} -> {[file], Files.make_current(state, which, file)}
      {:error, kind, path, state} -> cannot_open!(state, kind, path)
    end
  end

  defp default(state, which, _mode, [file | _]) do
    file = open!(Atom.to_string(which), file, state)
    {[file], Files.make_current(state, which, file)}
  end

  defp default!(state, which) do
    file = Files.current(state, which)

    if Files.fetch(state, file),
      do: file,
      else: raise(RuntimeError, value: "standard #{which} file is closed", position: :caller, state: state)
  end

  defp cannot_open!(state, kind, path) do
    raise RuntimeError, value: "cannot open file '#{path}' (#{Files.message(kind)})", position: :caller, state: state
  end

  defp open!(name, value, state) do
    cond do
      not Files.file?(state, value) -> raise ArgumentError.type_error(name, 1, "FILE*", Value.type_name(value))
      Files.fetch(state, value) -> value
      true -> closed!(state)
    end
  end

  defp closed!(state), do: raise(RuntimeError, value: "attempt to use a closed file", position: :caller, state: state)

  defp string!(name, args, n) do
    case Enum.at(args, n - 1) do
      value when is_binary(value) -> value
      value when is_number(value) -> Value.to_string(value)
      value -> raise ArgumentError.type_error(name, n, "string", Value.type_name(value))
    end
  end
end
