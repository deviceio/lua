defmodule Lua.VM.ClosureEntryTest do
  @moduledoc """
  A Lua function receives the same arguments however it is entered, whether the
  host, the standard library or the VM calls it, and whichever engine runs it.

  A function containing `and` or `or` has no bytecode encoding and runs in the
  interpreter; the same function without one runs compiled. Every cell runs one
  function body through one entry path under each engine and compares what the
  body saw with what Lua passes on that path.
  """

  use ExUnit.Case, async: true

  alias Lua.VM.Executor

  @moduletag :tmp_dir

  @force "local _q = true and 1 or 2"

  @prelude """
  function show(...)
    local parts = {}
    for i = 1, select("#", ...) do
      local v = select(i, ...)
      if type(v) == "table" then parts[i] = "table" else parts[i] = tostring(v) end
    end
    return select("#", ...) .. ":" .. table.concat(parts, ",")
  end
  function showi(...)
    #{@force}
    return show(...)
  end
  """

  @engines [:compiled, :interpreted]

  # {parameter list, number of named parameters, vararg?}
  @params [{"...", 0, true}, {"a, ...", 1, true}, {"a, b, c, ...", 3, true}, {"a, b", 2, false}]

  # A chunk is always a vararg function with no named parameters.
  @chunk_params [{"...", 0, true}]

  @arg_sets [[], [1], [1, 2, 3], [1, nil, 3, nil], Enum.to_list(1..200)]

  # Paths whose caller chooses the arguments.
  @open_paths [
    :call,
    :pcall,
    :xpcall,
    :call_metamethod,
    :pcall_call_metamethod,
    :load_chunk
  ]

  @host_paths [
    :host_call_function,
    :host_call_function!,
    :host_call_by_name,
    :host_call_displayed,
    :host_callback,
    :host_callback_bang
  ]

  # Paths where Lua decides the arguments.
  @fixed_paths [
    :sort,
    :gsub_captures,
    :gsub_whole_match,
    :gsub_table_index,
    :generic_for,
    :generic_for_call_metamethod,
    :index,
    :newindex,
    :unpack_index,
    :insert_newindex,
    :insert_len,
    :add,
    :sub,
    :mul,
    :div,
    :mod,
    :pow,
    :idiv,
    :band,
    :bor,
    :bxor,
    :shl,
    :shr,
    :concat,
    :eq,
    :lt,
    :le,
    :unm,
    :bnot,
    :len,
    :tostring,
    :format_tostring,
    :xpcall_handler,
    :load_reader,
    :require_chunk,
    :preload
  ]

  @binary %{
    add: "a + b",
    sub: "a - b",
    mul: "a * b",
    div: "a / b",
    mod: "a % b",
    pow: "a ^ b",
    idiv: "a // b",
    band: "a & b",
    bor: "a | b",
    bxor: "a ~ b",
    shl: "a << b",
    shr: "a >> b",
    concat: "a .. b",
    eq: "a == b",
    lt: "a < b",
    le: "a <= b"
  }

  @unary %{unm: "-a", bnot: "~a", len: "#a"}

  for path <- @open_paths ++ @host_paths ++ @fixed_paths do
    test "#{path} passes the same arguments to both engines", %{tmp_dir: tmp_dir} do
      failures =
        for cell <- cells(unquote(path), tmp_dir), got = run(cell), got != cell.expected do
          {cell.engine, cell.params, cell.args, got: got, expected: cell.expected}
        end

      assert failures == []
    end
  end

  test "the two bodies run on different engines" do
    for {engine, tag} <- [compiled: :compiled_closure, interpreted: :lua_closure] do
      source = "return function(...) #{force(engine)} return ... end"
      {[%{ref: closure}], _lua} = Lua.eval!(Lua.new(), source, decode: false)

      assert elem(closure, 0) == tag
    end
  end

  test "every argument a function forwards with `return ...` reaches the caller" do
    for engine <- @engines, args <- @arg_sets do
      source = "f = function(...) #{force(engine)} return ... end"
      lua = Lua.new()
      {_, lua} = Lua.eval!(lua, source)

      assert {:ok, ^args, _lua} = Lua.call_function(lua, [:f], args)
      assert {^args, _lua} = Lua.call_function!(lua, [:f], args)
      assert {^args, _lua} = Lua.eval!(lua, "return f(#{literals(args)})")
      assert {[true | ^args], _lua} = Lua.eval!(lua, "return pcall(#{literals(["f" | args], :raw_head)})")
    end
  end

  for engine <- @engines do
    test "running out of time in the #{engine} engine leaves no source position behind a host call" do
      lua = Lua.set!(Lua.new(), [:sleep], fn _ -> Process.sleep(60) && [] end)
      source = "f = function() #{force(unquote(engine))}\n sleep()\n print() end"
      {_, lua} = Lua.eval!(lua, source)
      before = Executor.current_position()

      assert {:error, error, _lua} = lua |> Lua.set_deadline(30) |> Lua.call_function([:f], [])
      assert Exception.message(error) =~ "deadline exceeded"
      assert Executor.current_position() == before
    end
  end

  @doc false
  def paths, do: @open_paths ++ @host_paths ++ @fixed_paths

  @doc false
  def cells(path, tmp_dir) do
    params = if path in [:load_chunk, :require_chunk], do: @chunk_params, else: @params
    arg_sets = if path in @fixed_paths, do: [:fixed], else: @arg_sets

    for engine <- @engines, {list, named, vararg?} <- params, args <- arg_sets do
      id = "#{path}-#{engine}-#{named}-#{vararg?}"
      build(path, %{engine: engine, params: list, named: named, vararg?: vararg?, args: args, id: id}, tmp_dir)
    end
  end

  defp force(:compiled), do: ""
  defp force(:interpreted), do: @force

  # The body records what it was called with in `OUT`, then does what the path
  # needs of its return value.
  defp body(cell, result) do
    observation =
      if cell.vararg? do
        named = if cell.named == 0, do: "", else: cell.params |> String.split(", ...") |> hd()

        """
        local t = {...}
        local present = 0
        for _ in pairs(t) do present = present + 1 end
        if OUT == nil then
          OUT = show(#{named}) .. "|" .. select("#", ...) .. "|" .. show(...) .. "|"
            .. show(table.unpack(t, 1, select("#", ...))) .. "|" .. showi(...) .. "|" .. present
        end
        """
      else
        "if OUT == nil then OUT = show(#{cell.params}) end"
      end

    Enum.join([force(cell.engine), observation, result], "\n")
  end

  defp function(cell, result), do: "f = function(#{cell.params})\n#{body(cell, result)}\nend"

  defp expected(cell, args) do
    {named, rest} = Enum.split(args, cell.named)
    named = named ++ List.duplicate(nil, cell.named - length(named))

    if cell.vararg? do
      rest = show(rest)
      count = Enum.count(Enum.drop(args, cell.named), &(&1 != nil))
      "#{show(named)}|#{length(Enum.drop(args, cell.named))}|#{rest}|#{rest}|#{rest}|#{count}"
    else
      show(named)
    end
  end

  defp show(values) do
    "#{length(values)}:" <> Enum.map_join(values, ",", &shown/1)
  end

  defp shown(nil), do: "nil"
  defp shown(:table), do: "table"
  defp shown(value), do: to_string(value)

  defp literals(args), do: Enum.map_join(args, ", ", &literal/1)
  defp literals([head | args], :raw_head), do: Enum.join([head | Enum.map(args, &literal/1)], ", ")

  defp literals([first, second | args], :raw_two), do: Enum.join([first, second | Enum.map(args, &literal/1)], ", ")

  defp literal(nil), do: "nil"
  defp literal(value) when is_integer(value), do: Integer.to_string(value)

  defp script(definition, run), do: Enum.join([@prelude, definition, run, "return OUT"], "\n")

  defp finish(cell, source, seen, extra \\ %{}) do
    Map.merge(cell, Map.merge(%{source: source, expected: expected(cell, seen)}, extra))
  end

  defp build(path, cell, _tmp_dir) when path in [:call, :pcall, :xpcall, :call_metamethod, :pcall_call_metamethod] do
    args = cell.args

    {run, seen} =
      case path do
        :call -> {"f(#{literals(args)})", args}
        :pcall -> {"assert(pcall(#{literals(["f" | args], :raw_head)}))", args}
        :xpcall -> {"assert(xpcall(#{literals(["f", "print" | args], :raw_two)}))", args}
        :call_metamethod -> {"setmetatable({}, {__call = f})(#{literals(args)})", [:table | args]}
        :pcall_call_metamethod -> {"assert(pcall(#{call_table(args)}))", [:table | args]}
      end

    finish(cell, script(function(cell, "return OUT"), run), seen)
  end

  defp build(:load_chunk, cell, _tmp_dir) do
    chunk = "load([==[\n#{body(cell, "return OUT")}\n]==])(#{literals(cell.args)})"

    finish(cell, script("", chunk), cell.args)
  end

  defp build(path, cell, _tmp_dir) when path in @host_paths do
    finish(cell, script(function(cell, "return OUT"), ""), cell.args, %{host: path})
  end

  defp build(:require_chunk, cell, tmp_dir) do
    name = "mod_#{cell.engine}"
    file = Path.join(tmp_dir, name <> ".lua")
    File.write!(file, body(cell, "return OUT"))

    run = ~s|package.path = [[#{tmp_dir}/?.lua]]\nrequire("#{name}")|

    finish(cell, script("", run), [name, file], %{module_path: Path.join(tmp_dir, "?.lua")})
  end

  # Lua 5.3 gives a preload loader the module name and nil.
  defp build(:preload, cell, _tmp_dir) do
    run = ~s|package.preload["pre"] = f\nrequire("pre")|

    finish(cell, script(function(cell, "return OUT"), run), ["pre", nil])
  end

  defp build(path, cell, _tmp_dir) do
    {result, run, seen} = fixed(path)
    finish(cell, script(function(cell, result), run), seen)
  end

  defp fixed(:sort), do: {"return false", "table.sort({2, 1}, f)", [1, 2]}
  defp fixed(:gsub_captures), do: {"return OUT", ~s|string.gsub("ab", "(a)(b)", f)|, ["a", "b"]}
  defp fixed(:gsub_whole_match), do: {"return OUT", ~s|string.gsub("ab", "ab", f)|, ["ab"]}

  defp fixed(:gsub_table_index),
    do: {"return OUT", ~s|string.gsub("k", "k", setmetatable({}, {__index = f}))|, [:table, "k"]}

  defp fixed(:generic_for), do: {"return nil", ~s|for _ in f, "s", "c" do end|, ["s", "c"]}

  defp fixed(:generic_for_call_metamethod),
    do: {"return nil", ~s|for _ in setmetatable({}, {__call = f}), "s", "c" do end|, [:table, "s", "c"]}

  defp fixed(:index), do: {"return 1", "local _ = setmetatable({}, {__index = f}).key", [:table, "key"]}
  defp fixed(:newindex), do: {"return", "setmetatable({}, {__newindex = f}).key = 5", [:table, "key", 5]}
  defp fixed(:unpack_index), do: {"return 1", "table.unpack(setmetatable({}, {__index = f}), 1, 1)", [:table, 1]}

  defp fixed(:insert_newindex), do: {"return", "table.insert(setmetatable({}, {__newindex = f}), 9)", [:table, 1, 9]}

  defp fixed(:insert_len), do: {"return 0", "table.insert(setmetatable({}, {__len = f}), 9)", [:table, :table]}

  defp fixed(:tostring), do: {~s|return "x"|, "tostring(setmetatable({}, {__tostring = f}))", [:table]}

  defp fixed(:format_tostring),
    do: {~s|return "x"|, ~s|string.format("%s", setmetatable({}, {__tostring = f}))|, [:table]}

  defp fixed(:xpcall_handler), do: {"return 1", "xpcall(error, f, {})", [:table]}
  defp fixed(:load_reader), do: {"return nil", "load(f)", []}

  defp fixed(name) when is_map_key(@binary, name),
    do: {"return true", operands("__#{name}", @binary[name]), [:table, :table]}

  # Lua passes the operand of a unary metamethod twice.
  defp fixed(name) when is_map_key(@unary, name), do: {"return 1", operands("__#{name}", @unary[name]), [:table, :table]}

  defp operands(event, expression) do
    "local mt = {#{event} = f}\nlocal a, b = setmetatable({}, mt), setmetatable({}, mt)\nlocal _ = #{expression}"
  end

  defp call_table(args), do: literals(["setmetatable({}, {__call = f})" | args], :raw_head)

  defp new_lua(%{module_path: pattern}), do: [sandboxed: []] |> Lua.new() |> Lua.set_lua_paths(pattern)
  defp new_lua(_cell), do: Lua.new(sandboxed: [])

  defp run(%{host: path} = cell) do
    lua =
      cell
      |> new_lua()
      |> Lua.set!([:host], fn [fun | args], lua ->
        {:ok, results, lua} = Lua.call_function(lua, fun, args)
        {results, lua}
      end)
      |> Lua.set!([:host_bang], fn [fun | args], lua -> Lua.call_function!(lua, fun, args) end)

    {_, lua} = Lua.eval!(lua, cell.source)
    [result] = host_call(path, lua, cell.args)
    result
  end

  defp run(cell) do
    {[result], _lua} = Lua.eval!(new_lua(cell), cell.source)
    result
  end

  defp host_call(:host_call_function, lua, args) do
    {[closure], lua} = Lua.eval!(lua, "return f", decode: false)
    {:ok, results, _lua} = Lua.call_function(lua, closure, args)
    results
  end

  defp host_call(:host_call_function!, lua, args) do
    {[closure], lua} = Lua.eval!(lua, "return f", decode: false)
    {results, _lua} = Lua.call_function!(lua, closure, args)
    results
  end

  defp host_call(:host_call_by_name, lua, args) do
    {results, _lua} = Lua.call_function!(lua, [:f], args)
    results
  end

  defp host_call(:host_call_displayed, lua, args) do
    {[closure], lua} = Lua.eval!(lua, "return f")
    {results, _lua} = Lua.call_function!(lua, closure, args)
    results
  end

  defp host_call(:host_callback, lua, args), do: called_back(lua, "host", args)
  defp host_call(:host_callback_bang, lua, args), do: called_back(lua, "host_bang", args)

  defp called_back(lua, host, args) do
    {results, _lua} = Lua.eval!(lua, "return #{literals([host <> "(f" | args], :raw_head)})")
    results
  end
end
