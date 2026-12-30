defmodule Lua.ErrorPositionsTest do
  @moduledoc """
  Every kind of runtime error, raised from every kind of place, says which line
  it came from: in the host's exception, and, for a string error value, as the
  `source:line: ` prefix Lua 5.3 puts on what `pcall` returns.
  """
  use ExUnit.Case, async: true

  # `{name, snippet, value}`. The failing line is the last line of the snippet.
  # `value` is what the raised Lua value looks like: a `:string` carries the
  # position prefix, anything else is handed over untouched.
  @kinds [
    index_nil: {"local t\nlocal r = t.x", :string},
    index_number: {"local n = 5\nlocal r = n.x", :string},
    index_boolean: {"local b = true\nlocal r = b[1]", :string},
    index_nil_global: {"local r = nothing.x", :string},
    index_nested: {"local a = {}\nlocal r = a.b.c", :string},
    set_field_of_nil: {"local t\nt.x = 1", :string},
    set_index_of_nil: {"local t\nt[1] = 2", :string},
    set_nil_key: {"local t = {}\nlocal k\nt[k] = 1", :string},
    set_nan_key: {"local t = {}\nlocal k = 0/0\nt[k] = 1", :string},
    constructor_nil_key: {"local k\nlocal t = {[k] = 1}", :string},
    method_on_nil: {"local t\nt:foo()", :string},
    missing_method: {"local t = {}\nt:foo()", :string},
    call_nil: {"nothing()", :string},
    call_number: {"local n = 1\nn()", :string},
    call_nil_field: {"local t = {}\nt.f()", :string},
    add: {"local a\nlocal r = a + 1", :string},
    add_registers: {"local a, b = {}, 1\nlocal r = a + b", :string},
    subtract: {"local a\nlocal r = a - 1", :string},
    multiply: {"local a = 'x'\nlocal r = a * 2", :string},
    divide: {"local a\nlocal r = a / 2", :string},
    modulo: {"local a\nlocal r = a % 2", :string},
    floor_divide: {"local a\nlocal r = a // 2", :string},
    power: {"local a\nlocal r = a ^ 2", :string},
    negate: {"local a\nlocal r = -a", :string},
    integer_divide_by_zero: {"local a = 0\nlocal r = 1 // a", :string},
    integer_modulo_by_zero: {"local a = 0\nlocal r = 1 % a", :string},
    concat_nil: {"local a\nlocal r = 'x' .. a", :string},
    concat_table: {"local r = {} .. 'x'", :string},
    less_than: {"local a\nlocal r = a < 2", :string},
    less_equal: {"local a\nlocal r = a <= 2", :string},
    greater_than: {"local a\nlocal r = a > 2", :string},
    greater_equal: {"local a\nlocal r = a >= 2", :string},
    compare_tables: {"local a, b = {}, {}\nlocal r = a < b", :string},
    compare_in_if: {"local a\nif a < 1 then end", :string},
    compare_in_while: {"local a\nwhile a < 1 do end", :string},
    length_of_nil: {"local a\nlocal r = #a", :string},
    length_of_number: {"local r = #5", :string},
    bitwise_float: {"local a = 1.5\nlocal r = a | 0", :string},
    bitwise_string: {"local a = 'x'\nlocal r = a & 1", :string},
    bitwise_nil: {"local a\nlocal r = a ~ 1", :string},
    shift_left: {"local a\nlocal r = a << 1", :string},
    shift_right: {"local a = {}\nlocal r = 1 >> a", :string},
    bitwise_not: {"local a\nlocal r = ~a", :string},
    for_initial: {"for i = {}, 2 do end", :string},
    for_limit: {"for i = 1, 'x' do end", :string},
    for_step: {"for i = 1, 2, {} do end", :string},
    for_in_number: {"for k in 5 do end", :string},
    for_in_nil: {"local f\nfor k in f do end", :string},
    error_string: {"error('boom')", :string},
    error_level_1: {"error('boom', 1)", :string},
    error_level_0: {"error('boom', 0)", "boom"},
    error_table: {"error({})", :table},
    error_number: {"error(42)", 42},
    error_nil: {"error()", nil},
    error_boolean: {"error(false)", false},
    assert_false: {"assert(false)", :string},
    assert_message: {"assert(false, 'msg')", :string},
    assert_table: {"assert(false, {})", :table},
    string_rep: {"string.rep()", :string},
    math_floor: {"math.floor('a')", :string},
    ipairs: {"ipairs(nil)", :string},
    setmetatable: {"setmetatable(1, {})", :string},
    tostring: {"tostring()", :string},
    table_insert: {"table.insert({}, 1, 2, 3)", :string},
    string_format: {"string.format('%d', 'x')", :string},
    tonumber: {"tonumber('1', 99)", :string},
    next: {"next({}, 'no')", :bare},
    string_method: {"local s = 'x'\ns:rep({})", :string},
    table_sort: {"table.sort({1, 'a'})", :bare},
    table_concat: {"table.concat({{}})", :string},
    load: {"load({})", :string},
    require: {"require('there_is_no_such_module')", :string},
    select: {"select(0)", :string},
    table_unpack: {"table.unpack(1)", :string},
    pairs: {"pairs(1)", :string},
    rawset: {"rawset({}, nil, 1)", :bare},
    string_char: {"string.char(999)", :string},
    add_metamethod_not_callable: {"local t = setmetatable({}, {__add = 1})\nlocal r = t + 1", :string},
    index_metamethod_not_indexable: {"local t = setmetatable({}, {__index = 5})\nlocal r = t.x", :string},
    index_metamethod_chain:
      {"local t = setmetatable({}, {__index = setmetatable({}, {__index = 5})})\nlocal r = t.x", :string},
    index_metamethod_method: {"local t = setmetatable({}, {__index = 5})\nt:x()", :string},
    newindex_metamethod_not_indexable: {"local t = setmetatable({}, {__newindex = 5})\nt.x = 1", :string},
    newindex_metamethod_index: {"local t = setmetatable({}, {__newindex = 5})\nt[1] = 1", :string},
    newindex_metamethod_in_insert: {"local t = setmetatable({}, {__newindex = 5})\ntable.insert(t, 1)", :bare}
  ]

  # Each context wraps a snippet, so that it fails somewhere else.
  @contexts [
    top_level: {"", ""},
    function: {"local function f()\n", "\nend\nf()"},
    closure: {"local x = 1\nlocal function mk() return function()\nlocal y = x\n", "\nend end\nmk()()"},
    method: {"local o = {}\nfunction o:m()\n", "\nend\no:m()"},
    nested_blocks: {"local function f()\nfor i = 1, 1 do\nif i == 1 then\n", "\nend\nend\nend\nf()"},
    tail_call: {"local function g()\n", "\nend\nlocal function f() return g() end\nf()"},
    sort_comparator: {"table.sort({3, 2, 1}, function(a, b)\n", "\nend)"},
    gsub_callback: {"string.gsub('abc', '%a', function(c)\n", "\nend)"},
    tostring_metamethod: {"local o = setmetatable({}, {__tostring = function()\n", "\nend})\ntostring(o)"},
    # `and` is not compiled yet, so this function runs on the interpreter.
    interpreter: {"local function f()\nlocal x\nlocal z = x and x\n", "\nend\nf()"}
  ]

  defp new_lua, do: Lua.new(sandboxed: [])

  defp wrap({before, rest}, snippet), do: before <> snippet <> rest

  defp line_of({before, _}, snippet), do: newlines(before) + newlines(snippet) + 1

  defp newlines(string), do: length(String.split(string, "\n")) - 1

  defp failure(lua, script) do
    Lua.eval!(lua, script)
    flunk("expected an error from:\n#{inspect(script)}")
  rescue
    e in Lua.RuntimeException -> e
  end

  # What is wrong with one cell, or nothing.
  defp problems(exception, value, source, line) do
    host =
      if {exception.source, exception.line} == {source, line},
        do: [],
        else: ["host position #{inspect({exception.source, exception.line})}"]

    if value?(value, exception.value, "#{source}:#{line}: "),
      do: host,
      else: ["value #{inspect(exception.value)}" | host]
  end

  defp value?(:string, actual, prefix), do: is_binary(actual) and String.starts_with?(actual, prefix)
  defp value?(:table, actual, _prefix), do: not is_binary(actual)
  # PUC-Lua raises these inside a function of its own, which has no line: the
  # exception knows the line, the value a script sees does not name it.
  defp value?(:bare, actual, prefix), do: is_binary(actual) and not String.starts_with?(actual, prefix)
  defp value?(expected, actual, _prefix), do: actual == expected

  describe "the fallback context" do
    test "really runs on the interpreter" do
      {:ok, chunk} = Lua.parse_chunk(wrap(@contexts[:interpreter], "nothing()"))
      assert [%{bytecode: nil}] = chunk.prototype.prototypes
    end
  end

  for {context, wrapper} <- @contexts do
    test "every kind of error, raised in #{context}" do
      wrapper = unquote(Macro.escape(wrapper))

      wrong =
        for {kind, {snippet, value}} <- @kinds,
            script = wrap(wrapper, snippet),
            problem <- problems(failure(new_lua(), script), value, "<eval>", line_of(wrapper, snippet)) do
          "#{kind}: #{problem}, expected line #{line_of(wrapper, snippet)}"
        end

      assert wrong == []
    end
  end

  test "every kind of error, raised in a parsed chunk" do
    wrapper = @contexts[:function]

    wrong =
      for {kind, {snippet, value}} <- @kinds,
          {:ok, chunk} = Lua.parse_chunk(wrap(wrapper, snippet)),
          problem <- problems(failure(new_lua(), chunk), value, "-no-source-", line_of(wrapper, snippet)) do
        "#{kind}: #{problem}"
      end

    assert wrong == []
  end

  @tag :tmp_dir
  test "every kind of error, raised in a required module", %{tmp_dir: dir} do
    wrapper = @contexts[:function]
    lua = Lua.set_lua_paths(new_lua(), Path.join(dir, "?.lua"))

    wrong =
      for {kind, {snippet, value}} <- @kinds,
          File.write!(Path.join(dir, "#{kind}.lua"), wrap(wrapper, snippet)) == :ok,
          exception = failure(lua, "require('#{kind}')"),
          source = exception.source || "",
          problem <- problems(exception, value, source, line_of(wrapper, snippet)) do
        "#{kind}: #{problem}"
      end

    assert wrong == []
  end

  test "pcall hands the script the same value" do
    wrong =
      for {kind, {snippet, value}} <- @kinds,
          script = "return select(2, pcall(function()\n#{snippet}\nend))",
          {results, _} = Lua.eval!(new_lua(), script),
          not value?(value, List.first(results), "<eval>:#{newlines(snippet) + 2}: ") do
        "#{kind}: #{inspect(results)}"
      end

    assert wrong == []
  end

  describe "a value that names no line" do
    # A function of the standard library that `pcall` calls itself was not
    # called from a line of Lua, as in PUC-Lua.
    for {name, call} <- [
          error: "pcall(error, 'boom')",
          string_rep: "pcall(string.rep)",
          table_insert: "pcall(table.insert, {}, 1, 2, 3)",
          rawset: "pcall(rawset, {}, nil, 1)",
          assert: "pcall(assert, false, 'boom')"
        ] do
      test "#{name} called by pcall" do
        assert {[false, value], _} = Lua.eval!(new_lua(), "return #{unquote(call)}")
        refute value =~ "<eval>"
      end
    end
  end

  describe "an error inside a native function that a metamethod calls" do
    for event <- ["__index", "__newindex"], body <- ["rawset({}, nil, 1)", "table.sort({1, 'a'})"] do
      test "#{body} in #{event} is not placed at the outer operation" do
        script = """
        local t = setmetatable({}, {#{unquote(event)} = function()
          #{unquote(body)}
        end})
        return select(2, pcall(function()
          #{if unquote(event) == "__index", do: "local x = t.x", else: "t.x = 1"}
        end))
        """

        assert {[value], _} = Lua.eval!(new_lua(), script)
        refute value =~ "<eval>"
      end
    end

    test "a native function as __index names no line" do
      script = """
      local t = setmetatable({}, {__index = rawset})
      return select(2, pcall(function()
        local x = t.x
      end))
      """

      assert {[value], _} = Lua.eval!(new_lua(), script)
      refute value =~ "<eval>"
    end
  end

  test "the copy a position makes of a caught assert message counts against the budget" do
    script = """
    local message = string.rep('a', 16000)
    for i = 1, 100 do pcall(function() assert(false, message) end) end
    """

    lua = Lua.new(max_instructions: 100_000)
    assert_raise Lua.RuntimeException, ~r/instruction budget/, fn -> Lua.eval!(lua, script) end
  end

  describe "error with a level" do
    test "pcall calling error itself counts from the line calling pcall" do
      script = """
      local function f() return select(2, pcall(error, 'b', 3)) end
      local one = select(2, pcall(error, 'a', 1))
      local two = select(2, pcall(error, 'a', 2))
      return one, two, f()
      """

      # Past the line calling `pcall` there is no position.
      assert {["a", "<eval>:3: a", "b"], _} = Lua.eval!(new_lua(), script)
    end

    test "level 2 names the line of the caller" do
      script = """
      local function check()
        error('bad', 2)
      end
      local function run()
        check()
      end
      return select(2, pcall(run))
      """

      assert {["<eval>:5: bad"], _} = Lua.eval!(new_lua(), script)
    end

    test "level 2 names no line when the caller is pcall" do
      script = """
      local function check()
        error('bad', 2)
      end
      return select(2, pcall(check))
      """

      assert {["bad"], _} = Lua.eval!(new_lua(), script)
    end

    test "rethrowing with level 0 keeps the first position" do
      script = """
      local ok, first = pcall(function()
        error('boom')
      end)
      return select(2, pcall(function()
        error(first, 0)
      end))
      """

      assert {["<eval>:2: boom"], _} = Lua.eval!(new_lua(), script)
    end
  end

  # `{name, program, line}`: the line the reference interpreter names for a
  # program which spans lines.
  @multiline [
    call_chain: {"local t = {}\nlocal r = t\n  .a\n  .b", 4},
    method_chain: {"local s = 'x'\nlocal r = s\n  :upper()\n  :nope()", 4},
    concat: {"local r = 'x'\n  .. 'y'\n  .. nothing", 3},
    operator: {"local r = 1\n  + 2\n  + nothing", 3},
    operand_below: {"local r = 1 +\n  nothing", 1},
    index_below: {"local r = nothing\n  .x", 2},
    table_field: {"local t = {\n  a = 1,\n  b = nothing.x,\n  c = 2\n}", 3},
    table_call: {"local t = {\n  1,\n  f = nothing(),\n}", 3},
    call_over_lines: {"nothing(\n  1,\n  2\n)", 1},
    error_over_lines: {"error(\n  'boom'\n)", 1},
    right_of_and: {"if true and\n  nothing.x then end", 2},
    right_of_or: {"local r = false or\n  nothing.x", 2},
    after_and: {"local a = true and\n  1\nlocal r = nothing.x", 3},
    assignment_value: {"local t = {}\nt.x =\n  nothing.y", 3},
    elseif_condition: {"if false then\n  local a = 1\nelseif nothing.x then\nend", 3},
    while_condition_again: {"local n = 1\nwhile n < 2 do\n  local q = 1\n  n = {}\nend", 2},
    while_index_again: {"local t = {x = 1}\nwhile t.x do\n  local q = 1\n  t = nil\nend", 2},
    repeat_condition: {"repeat\n  local x = 1\nuntil nothing.x", 3},
    method_lookup_above_its_arguments: {"local t\nt:foo\n()", 2},
    method_lookup_above_its_string: {"local t\nt:foo\n'x'", 2},
    method_lookup_above_its_table: {"local t\nt:foo\n{}", 2},
    method_call_below_its_name: {"local t = {}\nt:foo\n()", 3},
    iterator_again:
      {"local n = 0\nlocal function it()\n  n = n + 1\n  if n == 2 then error('again', 2) end\n  return n\nend\nfor _ in it do\n  local z = 1\nend",
       7},
    after_a_call_returns:
      {"local function helper(x)\n  local y = x\n\n  return y\nend\nlocal r = helper(1) + nothing", 6},
    after_a_call_in_the_same_statement:
      {"local function helper(x)\n  return x and x\nend\nlocal r = {helper(1), nothing.x}", 4},
    newindex_level_2:
      {"local t = setmetatable({}, {__newindex = function()\n  error('read only', 2)\nend})\nlocal z = 1\nt.x = 1", 5},
    index_level_2:
      {"local t = setmetatable({}, {__index = function()\n  error('unknown', 2)\nend})\nlocal z = 1\nlocal r = t.x", 5}
  ]

  describe "a statement which spans lines" do
    for {name, {program, line}} <- @multiline, context <- [:top_level, :function, :interpreter] do
      test "#{name}, in #{context}" do
        wrapper = @contexts[unquote(context)]
        {before, _} = wrapper
        line = newlines(before) + unquote(line)

        exception = failure(new_lua(), wrap(wrapper, unquote(program)))

        assert String.starts_with?(exception.value, "<eval>:#{line}: ")
        # With `error(_, 2)` the value names the caller, and the exception the
        # line which raised.
        if unquote(name) not in [:iterator_again, :newindex_level_2, :index_level_2],
          do: assert({exception.source, exception.line} == {"<eval>", line})
      end
    end

    test "a chunk of its own name is named, and the caller's line comes back after it" do
      script = """
      local f = load([[
      local t = ...

      return t.a.b
      ]], "@other.lua")
      local _, inner = pcall(f, {})
      local _, outer = pcall(function()
        f({a = {}})
        return nothing.x
      end)
      return inner, outer
      """

      assert {[inner, outer], _} = Lua.eval!(new_lua(), script)
      assert inner =~ ~r/^other\.lua:3: /
      assert outer =~ ~r/^<eval>:9: /
    end
  end

  describe "the lines of a statement which spans lines, against reference Lua" do
    @describetag :differential
    @describetag :tmp_dir

    for {name, {program, line}} <- @multiline do
      test "#{name}", %{tmp_dir: dir} do
        path = Path.join(dir, "case.lua")
        File.write!(path, unquote(program))

        {output, 1} = System.cmd("lua", [path], stderr_to_stdout: true)

        assert [_, line] = Regex.run(~r/case\.lua:(\d+):/, output)
        assert String.to_integer(line) == unquote(line)
      end
    end
  end

  # The tables above, crossed with each other and run through `lua` as well, so
  # that the expected lines are the reference's and not only ours.
  describe "every kind of error in every context, against reference Lua" do
    @describetag :differential
    @describetag :tmp_dir

    # Where the reference differs: a library function it writes in C names no
    # line (`table.sort`, `next`, `rawset`, `table.insert`, `table.unpack`), and
    # `ipairs(nil)` and `pairs(1)` do not raise there at all.
    @reference_differs [
      :table_sort,
      :next,
      :rawset,
      :newindex_metamethod_in_insert,
      :table_unpack,
      :ipairs,
      :pairs
    ]

    for {context, _} <- @contexts do
      test "raised in #{context}", %{tmp_dir: dir} do
        wrapper = @contexts[unquote(context)]

        cases =
          for {name, {snippet, :string}} <- @kinds, name not in @reference_differs do
            {name, wrap(wrapper, snippet), line_of(wrapper, snippet)}
          end

        driver =
          Enum.map_join(cases, fn {name, program, _} ->
            "print('#{name}', select(2, pcall(load([==[\n#{program}]==], '=case'))))\n"
          end)

        path = Path.join(dir, "driver.lua")
        File.write!(path, driver)

        {output, 0} = System.cmd("lua", [path])

        wrong =
          for {name, _, line} <- cases,
              not String.contains?(output, "#{name}\tcase:#{line}: ") do
            {name, line, Regex.run(~r/^#{name}\t.*$/m, output)}
          end

        assert wrong == []
      end
    end
  end
end
