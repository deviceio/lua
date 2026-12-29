defmodule Lua.FilesExitTest do
  @moduledoc "What a script wrote reaches the file system however the evaluation ends."
  use ExUnit.Case, async: true

  alias Lua.Sandbox
  alias Lua.TestStorage

  @write ~S"""
  local f = io.open("/f", "w")
  f:write("new")
  """

  # Each way a script can be stopped, as the lines that follow the write.
  @endings %{
    finishes: "",
    error: ~S[error("boom")],
    error_with_a_table: ~S[error({code = 1})],
    runtime_error: ~S[local x = nil; x.y = 1],
    host_raise: "stop_raise()",
    host_raise_with_state: "stop_raise_2()",
    host_error_return: "stop_error()",
    host_error_with_table: "stop_error_table()",
    host_throw: "stop_throw()",
    host_throw_with_state: "stop_throw_2()",
    host_exit: "stop_exit()",
    host_exit_with_state: "stop_exit_2()",
    host_erlang_error: "stop_erlang()",
    throw_through_pcall: "pcall(stop_throw)",
    exit_in_a_nested_function: "local function a() stop_exit() end; a()",
    exit_from_a_metamethod: "local t = setmetatable({}, {__index = stop_exit_2}); local x = t.k",
    throw_from_a_gsub_callback: ~S[string.gsub("a", "a", stop_throw)],
    throw_from_a_sort_comparator: "table.sort({2, 1}, stop_throw_2)",
    throw_from_print: ~S[print("throw")],
    exit_from_print: ~S[print("exit")],
    raise_from_print: ~S[print("raise")],
    exit_from_io_write: ~S[io.write("exit")],
    instruction_budget: "while true do end",
    budget_in_file_work: ~S[for i = 1, 1e9 do f:write("") end]
  }

  defp stop("throw"), do: throw(:thrown)
  defp stop("exit"), do: exit(:gone)
  defp stop("raise"), do: raise("boom")
  defp stop(_other), do: :ok

  defp new(opts \\ []) do
    storage = TestStorage.new(%{"/f" => "old", "/log" => "a"})

    lua =
      [sandbox: Sandbox.files(storage), max_instructions: 100_000, stdout: &(&1 |> String.trim() |> stop())]
      |> Keyword.merge(opts)
      |> Lua.new()
      |> Lua.set!([:stop_raise], fn _args -> raise "boom" end)
      |> Lua.set!([:stop_raise_2], fn _args, _state -> raise "boom" end)
      |> Lua.set!([:stop_error], fn _args -> {:error, "no"} end)
      |> Lua.set!([:stop_error_table], fn _args, state -> {:error, %{code: 2}, state} end)
      |> Lua.set!([:stop_throw], fn _args -> throw(:thrown) end)
      |> Lua.set!([:stop_throw_2], fn _args, _state -> throw(:thrown) end)
      |> Lua.set!([:stop_exit], fn _args -> exit(:gone) end)
      |> Lua.set!([:stop_exit_2], fn _args, _state -> exit(:gone) end)
      |> Lua.set!([:stop_erlang], fn _args -> :erlang.error(:badarg) end)

    {lua, storage}
  end

  # How it ended: a value, or what came out of the call.
  defp outcome(fun) do
    fun.()
    :returned
  catch
    kind, reason -> {kind, reason}
  end

  @entries %{
    eval: &__MODULE__.run_eval/2,
    eval!: &__MODULE__.run_eval!/2,
    eval_a_chunk: &__MODULE__.run_chunk/2,
    eval_a_chunk!: &__MODULE__.run_chunk!/2,
    call_function: &__MODULE__.run_call/2,
    call_function!: &__MODULE__.run_call!/2
  }

  def run_eval(lua, script), do: Lua.eval(lua, script)
  def run_eval!(lua, script), do: Lua.eval!(lua, script)
  def run_chunk(lua, script), do: Lua.eval(lua, lua |> Lua.load_chunk!(script) |> elem(0))
  def run_chunk!(lua, script), do: Lua.eval!(lua, lua |> Lua.load_chunk!(script) |> elem(0))
  def run_call(lua, script), do: with_function(lua, script, &Lua.call_function/3)
  def run_call!(lua, script), do: with_function(lua, script, &Lua.call_function!/3)

  defp with_function(lua, script, call) do
    {_, lua} = Lua.eval!(lua, "function main() #{script} end")
    call.(lua, [:main], [])
  end

  for {entry, _} <- @entries, {ending, lines} <- @endings do
    test "#{entry}: #{ending}" do
      {lua, storage} = new()
      run = @entries[unquote(entry)]

      outcome(fn -> run.(lua, @write <> unquote(lines)) end)

      assert TestStorage.read(storage, "/f") == "new"
    end
  end

  test "a deadline that passes in the script" do
    for {entry, run} <- @entries do
      {lua, storage} = new(max_instructions: :infinity)

      {lua, script} =
        {Lua.set_deadline(lua, 50), @write <> "while true do end"}

      outcome(fn -> run.(lua, script) end)

      assert TestStorage.read(storage, "/f") == "new", "#{entry}"
    end
  end

  # A host function runs Lua which is stopped by a `throw` or an `exit`, and
  # turns that into an exception with the same stack trace.
  for entry <- [:eval, :eval!, :call_function, :call_function!], line <- ["stop_exit()", "stop_throw()"] do
    test "#{entry}: #{line} turned into an exception saves once" do
      {lua, storage} = new()

      lua =
        Lua.set!(lua, [:safely], fn [f], lua ->
          try do
            Lua.call_function!(lua, f, [])
          catch
            kind, reason -> reraise RuntimeError, [message: "#{kind}: #{inspect(reason)}"], __STACKTRACE__
          end
        end)

      script = """
      local l = io.open("/log", "a")
      l:write("one")
      safely(function() l:write("two"); #{unquote(line)} end)
      """

      outcome(fn -> @entries[unquote(entry)].(lua, script) end)

      assert TestStorage.writes(storage) == [{"/log", "aonetwo"}]
    end
  end

  # The same with another host function between the two, which lets it pass.
  test "what stopped Lua two functions further in is saved once" do
    for entry <- [:eval, :eval!, :call_function, :call_function!] do
      {lua, storage} = new()

      lua =
        lua
        |> Lua.set!([:safely], fn [f], lua ->
          try do
            Lua.call_function!(lua, f, [])
          catch
            :exit, reason -> reraise RuntimeError, [message: inspect(reason)], __STACKTRACE__
          end
        end)
        |> Lua.set!([:apply_it], fn [f], lua -> Lua.call_function!(lua, f, []) end)

      script = """
      local l = io.open("/log", "a")
      l:write("one")
      safely(function() l:write("two"); apply_it(function() l:write("three"); stop_exit() end) end)
      """

      outcome(fn -> @entries[entry].(lua, script) end)

      assert TestStorage.writes(storage) == [{"/log", "aonetwothree"}], "#{entry}"
    end
  end

  test "a throw and an exit reach the host as they were" do
    for entry <- [:eval, :eval!, :call_function, :call_function!],
        {line, expected} <- [{"stop_throw()", {:exit_or_throw, :throw}}, {"stop_exit()", {:exit_or_throw, :exit}}] do
      {lua, _storage} = new()
      {:exit_or_throw, kind} = expected
      reason = if kind == :throw, do: :thrown, else: :gone

      for script <- [@write <> line, line] do
        assert outcome(fn -> @entries[entry].(lua, script) end) == {kind, reason}
      end
    end
  end

  test "the trace of an exit is that of the function, and holds no state" do
    {lua, _storage} = new()

    stacktrace =
      try do
        Lua.eval!(lua, @write <> "stop_exit()")
      catch
        :exit, :gone -> __STACKTRACE__
      end

    assert [{__MODULE__, _, _, _} | _] = stacktrace
    refute inspect(stacktrace, limit: :infinity) =~ "not saved"
    assert :erlang.external_size(stacktrace) < 10_000
  end

  test "a host function that catches a nested exit sees no state in the trace" do
    {lua, storage} = new()
    test = self()

    lua =
      lua
      |> Lua.put_private(:secret, "s3cret-value")
      |> Lua.set!([:careful], fn _args, state ->
        try do
          Lua.eval!(state, ~S[kept = "kept-global"; io.open("/log", "a"):write("b"); stop_exit()])
        catch
          :exit, :gone ->
            send(test, {:trace, __STACKTRACE__})
            {[], state}
        end
      end)

    Lua.eval!(lua, "careful()")

    assert_received {:trace, stacktrace}

    held =
      for {_, _, args, _} <- stacktrace, is_list(args), fun <- args, is_function(fun, 0) do
        fun.()
      end

    refute Enum.any?(held, &match?(%Lua.VM.State{}, &1))
    refute inspect(held, limit: :infinity, printable_limit: :infinity) =~ "s3cret-value"
    refute inspect(held, limit: :infinity, printable_limit: :infinity) =~ "kept-global"
    assert TestStorage.writes(storage) == []
  end

  # A `throw` or an `exit` turned into an error takes the files along, and
  # nothing else of what the inner script did, as without a file system.
  test "globals after a caught error are the same with and without files" do
    for sandbox <- [Sandbox.files(%{}), Sandbox.default()],
        stop <- [fn -> throw(:thrown) end, fn -> exit(:gone) end, fn -> raise "boom" end],
        raised <- [:reraise, :raise] do
      lua =
        [sandbox: sandbox]
        |> Lua.new()
        |> Lua.set!([:stop], fn _args, _state -> stop.() end)
        |> Lua.set!([:safely], fn _args, state ->
          try do
            Lua.eval!(state, ~S[inner = true; stop()])
          catch
            _, _ when raised == :reraise -> reraise RuntimeError, [message: "stopped"], __STACKTRACE__
            _, _ -> raise "stopped"
          end
        end)

      assert {[false, nil], _} = Lua.eval!(lua, "local ok = pcall(safely); return ok, inner")
    end
  end

  test "a file opened further in is still open after the error is caught" do
    {lua, storage} = new()

    lua =
      Lua.set!(lua, [:safely], fn [f], state ->
        try do
          Lua.call_function!(state, f, [])
        catch
          :exit, :gone -> reraise RuntimeError, [message: "stopped"], __STACKTRACE__
        end
      end)

    script = ~S"""
    pcall(safely, function() io.output("/out"); io.write("a"); stop_exit() end)
    io.write("b")
    local other = io.open("/other", "w")
    other:write("c")
    io.output():close()
    """

    Lua.eval!(lua, script)

    assert TestStorage.read(storage, "/out") == "ab"
    assert TestStorage.read(storage, "/other") == "c"
  end

  # The exit's Lua and the cleanup started from the same state, so the two gave
  # the same ids to different objects.
  test "an error that carries its own state takes no files from the trace of an earlier exit" do
    {lua, _storage} = new()

    lua =
      lua
      |> Lua.set!([:new_userdata], fn _args, state ->
        {ref, state} = Lua.encode!(state, {:userdata, %{some: "value"}})
        {[ref], state}
      end)
      |> Lua.set!([:safely], fn [f, cleanup], state ->
        try do
          Lua.call_function!(state, f, [])
        catch
          :exit, :gone ->
            stacktrace = __STACKTRACE__

            try do
              Lua.call_function!(state, cleanup, [])
            rescue
              error -> reraise error, stacktrace
            end
        end
      end)

    script = ~S"""
    pcall(safely,
      function() io.open("/a", "w"); io.open("/b", "w"); stop_exit() end,
      function()
        kept = {}
        for i = 1, 12 do kept[i] = new_userdata() end
        opened = io.open("/c", "w")
        error("cleanup failed")
      end)

    local types = {}
    for i = 1, 12 do
      if io.type(kept[i]) then types[#types + 1] = i end
    end

    return #types, io.type(opened)
    """

    assert {[0, "file"], _} = Lua.eval!(lua, script)
  end

  test "a default file closed before a caught exit reads as closed" do
    {lua, _storage} = new()

    lua =
      Lua.set!(lua, [:safely], fn [f], state ->
        try do
          Lua.call_function!(state, f, [])
        catch
          :exit, :gone -> reraise RuntimeError, [message: "stopped"], __STACKTRACE__
        end
      end)

    for {current, name} <- [{"io.output", "/out"}, {"io.input", "/f"}] do
      script = """
      pcall(safely, function() #{current}("#{name}"); #{current}():close(); stop_exit() end)
      return io.type(#{current}()), #{current}()
      """

      assert {["closed file", file], after_script} = Lua.eval!(lua, script, decode: false)
      assert {["closed file"], _} = Lua.call_function!(after_script, [:io, :type], [file])
    end

    script = ~S"""
    pcall(safely, function() io.output("/out"); io.output():close(); stop_exit() end)
    return pcall(io.write, "x")
    """

    assert {[false, message], _} = Lua.eval!(lua, script)
    assert message =~ "closed"
  end

  test "a trace kept from an earlier run brings no files into a later one" do
    {lua, storage} = new()

    lua =
      lua
      |> Lua.set!([:keep], fn [f], state ->
        try do
          Lua.call_function!(state, f, [])
        catch
          :exit, :gone -> send(self(), {:trace, __STACKTRACE__})
        end

        {[], state}
      end)
      |> Lua.set!([:raise_again], fn _args ->
        receive do
          {:trace, stacktrace} -> :erlang.raise(:exit, :again, stacktrace)
        end
      end)

    {_, later} =
      Lua.eval!(lua, ~S"""
      keep(function() io.open("/stale", "w"):write("x"); stop_exit() end)
      kept = {}
      for i = 1, 20 do kept[i] = {} end
      """)

    assert outcome(fn -> Lua.eval!(later, "raise_again()") end) == {:exit, :again}
    assert TestStorage.read(storage, "/stale") == ""
  end

  test "a script a host function runs on the same state" do
    for call <- [&Lua.call_function!/3, &Lua.call_function/3] do
      for line <- ["stop_exit()", "stop_throw()", ~S[error("boom")]] do
        {lua, storage} = new()

        lua =
          Lua.set!(lua, [:inner], fn _args, state ->
            {_, state} = Lua.eval!(state, "function deep() held:write('er') #{line} end")

            case call.(state, [:deep], []) do
              {:ok, _, state} -> {[], state}
              {:error, error, _state} -> raise error
              {_, state} -> {[], state}
            end
          end)

        outcome(fn -> Lua.eval!(lua, ~S[held = io.open("/f", "w"); held:write("new"); inner()]) end)

        assert TestStorage.read(storage, "/f") == "newer", line
      end
    end
  end

  test "what a script run by a host function flushed is not written again" do
    for line <- ["stop_exit()", "stop_throw()", ~S[error("boom")], "stop_raise()"],
        close <- ["held:flush()", "held:close()"],
        run <- [
          &Lua.eval(&1, &2),
          &Lua.eval!(&1, &2),
          &with_function(&1, &2, fn lua, name, args -> Lua.call_function(lua, name, args) end),
          &with_function(&1, &2, fn lua, name, args -> Lua.call_function!(lua, name, args) end)
        ] do
      {lua, storage} = new()

      lua =
        Lua.set!(lua, [:inner], fn _args, state ->
          case run.(state, "#{close} #{line}") do
            {:error, error, _state} -> raise error
            {_, state} -> {[], state}
          end
        end)

      outcome(fn -> Lua.eval!(lua, ~S[held = io.open("/log", "a"); held:write("b"); inner()]) end)

      assert TestStorage.writes(storage) == [{"/log", "ab"}], "#{line} after #{close}"
    end
  end

  test "a host function that catches the exit and goes on writes nothing twice" do
    {lua, storage} = new()

    lua =
      Lua.set!(lua, [:careful], fn _args, state ->
        try do
          Lua.call_function!(state, [:stop_exit_2], [])
        catch
          :exit, :gone -> {["caught"], state}
        end
      end)

    Lua.eval!(lua, ~S"""
    local log = io.open("/log", "a")
    log:write("b")
    assert(careful() == "caught")
    log:write("c")
    """)

    assert TestStorage.read(storage, "/log") == "abc"
    assert TestStorage.writes(storage) == [{"/log", "abc"}]
  end

  test "an appended line is saved once when the script stops" do
    for line <- ["stop_exit()", "stop_throw()", ~S[error("boom")], ~S[print("exit")]] do
      {lua, storage} = new()

      outcome(fn -> Lua.eval!(lua, ~s|io.open("/log", "a"):write("b") #{line}|) end)

      assert TestStorage.writes(storage) == [{"/log", "ab"}], line
    end
  end

  test "a host call without a script has nothing to lose" do
    {lua, storage} = new()

    assert outcome(fn -> Lua.call_function!(lua, [:stop_exit], []) end) == {:exit, :gone}
    assert TestStorage.writes(storage) == []
  end

  # Nothing runs in a process that is killed, so what was not saved yet is gone.
  test "a killed process saves nothing more" do
    {lua, storage} = new(max_instructions: :infinity)
    parent = self()
    lua = Lua.set!(lua, [:ready], fn _args -> send(parent, :ready) && [] end)

    {pid, ref} = spawn_monitor(fn -> Lua.eval!(lua, @write <> "ready() while true do end") end)
    assert_receive :ready
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}

    assert TestStorage.read(storage, "/f") == ""
  end
end
