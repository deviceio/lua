defmodule Lua.VM.SourceLimitTest do
  @moduledoc """
  `:max_source_bytes` at each place source comes in, and what compiling from
  inside a running script costs under `:max_instructions`.
  """
  use ExUnit.Case, async: true

  alias Lua.CompilerException
  alias Lua.RuntimeException
  alias Lua.VM.Limits

  # Four instructions for each byte a running script compiles.
  @per_byte 4

  # Above the size of the scripts below that call `load`.
  @limit 512
  @refusal "source exceeds max_source_bytes (#{@limit} bytes)"

  # Valid Lua of exactly `bytes` bytes that returns 1.
  defp source(bytes), do: String.pad_trailing("return 1", bytes)

  # `load` and `require` are sandboxed unless opened.
  defp new(opts), do: Lua.new([sandboxed: []] ++ opts)

  # Every way in. Each gives `:ok`, or the message source was refused with.
  defp run(:eval!, opts, source), do: rescued(fn -> Lua.eval!(new(opts), source) end)
  defp run(:load_chunk!, opts, source), do: rescued(fn -> Lua.load_chunk!(new(opts), source) end)

  defp run(:load_string, opts, source) do
    lua = Lua.set!(new(opts), [:source], source)
    loaded(Lua.eval!(lua, "local f, err = load(source) return f ~= nil, err"))
  end

  # The reader hands the source over seven bytes at a time.
  defp run(:load_reader, opts, source) do
    lua = Lua.set!(new(opts), [:source], source)

    loaded(
      Lua.eval!(lua, """
      local at = 1
      local f, err = load(function()
        local piece = source:sub(at, at + 6)
        at = at + 7
        return piece
      end)
      return f ~= nil, err
      """)
    )
  end

  defp run(:load_file!, opts, source, dir) do
    path = Path.join(dir, "file.lua")
    File.write!(path, source)
    rescued(fn -> Lua.load_file!(new(opts), path) end)
  end

  defp run(:require, opts, source, dir) do
    File.write!(Path.join(dir, "mod.lua"), source)
    lua = Lua.set_lua_paths(new(opts), Path.join(dir, "?.lua"))
    rescued(fn -> Lua.eval!(lua, "require('mod')") end)
  end

  defp loaded({[true, nil], _lua}), do: :ok
  defp loaded({[false, message], _lua}), do: message

  defp rescued(fun) do
    fun.()
    :ok
  rescue
    error in [CompilerException, RuntimeException] -> Exception.message(error)
  end

  for entry <- [:eval!, :load_chunk!, :load_string, :load_reader] do
    describe "#{entry}" do
      test "takes source of exactly max_source_bytes" do
        assert run(unquote(entry), [max_source_bytes: @limit], source(@limit)) == :ok
      end

      test "refuses one byte more" do
        assert run(unquote(entry), [max_source_bytes: @limit], source(@limit + 1)) =~ @refusal
      end

      test "has no limit with :infinity, the default" do
        assert run(unquote(entry), [max_source_bytes: :infinity], source(100_000)) == :ok
        assert run(unquote(entry), [], source(100_000)) == :ok
      end
    end
  end

  for entry <- [:load_file!, :require] do
    describe "#{entry}" do
      @describetag :tmp_dir

      test "takes source of exactly max_source_bytes", %{tmp_dir: dir} do
        assert run(unquote(entry), [max_source_bytes: @limit], source(@limit), dir) == :ok
      end

      test "refuses one byte more", %{tmp_dir: dir} do
        assert run(unquote(entry), [max_source_bytes: @limit], source(@limit + 1), dir) =~ @refusal
      end

      test "has no limit with :infinity, the default", %{tmp_dir: dir} do
        assert run(unquote(entry), [max_source_bytes: :infinity], source(100_000), dir) == :ok
        assert run(unquote(entry), [], source(100_000), dir) == :ok
      end
    end
  end

  describe "a file over the limit" do
    @describetag :tmp_dir

    # Far more than the memory the process below is allowed.
    @huge 1024 * 1024 * 1024

    # A file of `@huge` zero bytes that takes no room on disk.
    defp write_sparse(path) do
      {:ok, :ok} =
        File.open(path, [:write, :raw], fn file ->
          {:ok, _} = :file.position(file, @huge - 1)
          :ok = IO.binwrite(file, <<0>>)
        end)
    end

    # Runs `fun` in a process that is killed past 16 MiB, binaries included,
    # which reading the whole file would take it far past.
    defp in_small_process(fun) do
      heap = %{size: div(16 * 1024 * 1024, 8), kill: true, error_logger: false, include_shared_binaries: true}

      {_pid, ref} = :erlang.spawn_opt(fn -> exit({:done, fun.()}) end, [:monitor, {:max_heap_size, heap}])

      receive do
        {:DOWN, ^ref, :process, _pid, {:done, result}} -> result
        {:DOWN, ^ref, :process, _pid, reason} -> reason
      end
    end

    test "is refused by load_file! without being read", %{tmp_dir: dir} do
      path = Path.join(dir, "file.lua")
      write_sparse(path)

      message = in_small_process(fn -> rescued(fn -> Lua.load_file!(new(max_source_bytes: @limit), path) end) end)

      assert message =~ "#{@refusal} in file #{inspect(path)}"
    end

    test "is refused by require without being read", %{tmp_dir: dir} do
      path = Path.join(dir, "mod.lua")
      write_sparse(path)
      lua = Lua.set_lua_paths(new(max_source_bytes: @limit), Path.join(dir, "?.lua"))

      message = in_small_process(fn -> rescued(fn -> Lua.eval!(lua, "require('mod')") end) end)

      assert message =~ "error loading module 'mod' from file '#{path}'"
      assert message =~ @refusal
    end

    test "does not give way to a later module of the same name", %{tmp_dir: dir} do
      File.mkdir_p!(Path.join(dir, "later"))
      File.write!(Path.join(dir, "mod.lua"), source(@limit + 1))
      File.write!(Path.join(dir, "later/mod.lua"), source(@limit))
      lua = Lua.set_lua_paths(new(max_source_bytes: @limit), "#{dir}/?.lua;#{dir}/later/?.lua")

      assert rescued(fn -> Lua.eval!(lua, "require('mod')") end) =~ @refusal
    end

    # A device reports a size of zero and never ends, as a file that grows
    # after its size is read would.
    test "is read no further than the limit when its size does not say so" do
      assert in_small_process(fn -> Limits.read_source("/dev/zero", 100_000) end) ==
               {:too_large, "source exceeds max_source_bytes (100000 bytes)"}
    end

    test "takes a whole file of several reads at exactly the limit", %{tmp_dir: dir} do
      path = Path.join(dir, "long.lua")
      File.write!(path, source(200_000))

      assert Limits.read_source(path, 200_000) == {:ok, source(200_000)}
      assert {:too_large, _} = Limits.read_source(path, 199_999)
    end

    test "leaves a path that cannot be read as it was, however small the limit", %{tmp_dir: dir} do
      assert Limits.read_source(dir, 1) == {:error, :eisdir}
      assert Limits.read_source(Path.join(dir, "none.lua"), 1) == {:error, :enoent}
    end
  end

  test "the limit counts bytes, not characters" do
    source = ~s|return "é"|
    assert byte_size(source) == 11 and String.length(source) == 10

    assert run(:eval!, [max_source_bytes: 11], source) == :ok
    assert run(:eval!, [max_source_bytes: 10], source) =~ "max_source_bytes"
  end

  test "a load reader is not called again once the pieces pass the limit" do
    {[loaded, calls, message], _lua} =
      Lua.eval!(new(max_source_bytes: 1_000), """
      local calls = 0
      local f, err = load(function()
        calls = calls + 1
        return string.rep(" ", 100)
      end)
      return f, calls, err
      """)

    assert loaded == nil
    assert calls == 11
    assert message == "source exceeds max_source_bytes (1000 bytes)"
  end

  test "rejects a limit that is not a positive integer or :infinity" do
    for bad <- [0, -1, 1.5, "64", nil] do
      assert_raise ArgumentError, ~r/max_source_bytes/, fn -> Lua.new(max_source_bytes: bad) end
    end
  end

  describe "the compile charge" do
    # Compiles `source` from a script, under `budget`.
    defp load_under(budget, source) do
      lua = Lua.set!(new(max_instructions: budget), [:source], source)
      rescued(fn -> Lua.eval!(lua, "assert(load(source))") end)
    end

    test "load costs four instructions for each byte" do
      source = source(1_000)

      assert load_under(1_000 * @per_byte + 10, source) == :ok
      assert load_under(1_000 * @per_byte - 1, source) =~ "instruction budget exceeded"
    end

    test "is made before the compile, so source the budget cannot afford is not read" do
      broken = String.pad_trailing("this is not lua", 1_000)

      assert load_under(100, broken) =~ "instruction budget exceeded"
      assert load_under(10_000, broken) =~ "isn't a Lua statement"
    end

    test "a script that runs out in load gets the budget error pcall can catch" do
      lua = Lua.set!(new(max_instructions: 100_000), [:source], source(10_000))

      {[loads, ok, message], _lua} =
        Lua.eval!(lua, """
        local loads = 0
        local ok, err = pcall(function()
          while true do
            load(source)
            loads = loads + 1
          end
        end)
        return loads, ok, err
        """)

      assert loads == 2
      assert ok == false
      assert message =~ "instruction budget exceeded"
    end

    test "nothing is charged without a budget" do
      assert load_under(:infinity, source(1_000_000)) == :ok
    end

    @tag :tmp_dir
    test "require is charged for the first load of a module and not the next", %{tmp_dir: dir} do
      File.write!(Path.join(dir, "mod.lua"), source(1_000))
      paths = Path.join(dir, "?.lua")

      short = Lua.set_lua_paths(new(max_instructions: 1_000 * @per_byte - 1), paths)
      assert rescued(fn -> Lua.eval!(short, "require('mod')") end) =~ "instruction budget exceeded"

      enough = Lua.set_lua_paths(new(max_instructions: 1_000 * @per_byte + 1_000), paths)
      assert rescued(fn -> Lua.eval!(enough, "for i = 1, 100 do require('mod') end") end) == :ok
    end

    @tag :tmp_dir
    test "source that does not compile is charged each time it is tried", %{tmp_dir: dir} do
      File.write!(Path.join(dir, "broken.lua"), String.pad_trailing("this is not lua", 1_000))

      for attempt <- ["pcall(require, 'broken')", "load(source)"] do
        lua =
          [max_instructions: 10_000]
          |> new()
          |> Lua.set_lua_paths(Path.join(dir, "?.lua"))
          |> Lua.set!([:source], String.pad_trailing("this is not lua", 1_000))

        # Each try costs 4_000, so two fit and the third does not.
        assert rescued(fn -> Lua.eval!(lua, "#{attempt} #{attempt} for i = 1, 100 do end") end) == :ok

        assert rescued(fn -> Lua.eval!(lua, "#{attempt} #{attempt} #{attempt} for i = 1, 100 do end") end) =~
                 "instruction budget exceeded"
      end
    end

    test "the deadline is checked before a script compiles" do
      lua =
        []
        |> new()
        |> Lua.set!([:wait], fn _ ->
          Process.sleep(200)
          []
        end)
        |> Lua.set_deadline(100)

      assert rescued(fn -> Lua.eval!(lua, "wait() load('this is not lua')") end) =~ "deadline exceeded"
    end
  end
end
