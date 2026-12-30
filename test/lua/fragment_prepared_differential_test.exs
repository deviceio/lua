defmodule Lua.FragmentPreparedDifferentialTest do
  @moduledoc """
  A template compiled with its module and the same template compiled when it runs
  are the same program: values, errors, lines, origins, instructions counted and
  tables made, on the dispatcher and the interpreter.

  The templates are random programs, read as the sigil reads its text.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Lua.Fragment
  alias Lua.Fragment.Prepared
  alias Lua.Fragment.Template
  alias Lua.Test.Encoder.Wrapper

  @unlimited %{max_source_bytes: :infinity, max_nesting_depth: :infinity}

  @prelude """
  local n, x, y = 0, ...
  local out = {}
  local function show(v, d)
    if type(v) ~= "table" then return type(v) .. ":" .. (tostring(v):gsub("0x%x+", "")) end
    if d > 2 then return "T" end
    local r = "t" .. #v
    for i = 1, #v do r = r .. show(v[i], d + 1) .. "," end
    return r .. ".k=" .. show(v.k, d + 1)
  end
  local function log(...) for i = 1, select("#", ...) do out[#out + 1] = show((select(i, ...)), 0) end end
  local function f(a, ...) log(a) return a, ... end
  """

  @operators ~w"+ - * / // % ^ .. & | ~ << >> == ~= < <= > >= and or"

  @tag timeout: 300_000
  property "both ways of compiling a template give one program" do
    check all(
            text <- resize(program(), 20),
            values <- list_of(resize(value(), 8), length: 40),
            max_runs: 300,
            max_shrinking_steps: 100
          ) do
      {template, positions, prepared} = read(text)

      if prepared do
        filled = Prepared.fill(template, prepared, Enum.zip(Stream.cycle(values), positions))
        ready = Fragment.to_chunk(filled, nil, @unlimited)
        compiled = Fragment.to_chunk(%{filled | prepared: nil}, nil, @unlimited)

        refute inspect(ready.prototype, limit: :infinity, printable_limit: :infinity) =~ "lua_param"

        for engine <- [& &1, &interpreted/1], options <- [[max_instructions: 5_000], [max_instructions: 60]] do
          assert outcome(engine.(ready), options) === outcome(engine.(compiled), options)
        end
      end
    end
  end

  # Apart from the property above, where a fragment in any value would send
  # nearly every program to be compiled when run.
  property "a value that holds a fragment is filled alike both ways" do
    {template, positions, prepared} =
      read(~S|local a, b = #{0}, {#{0}} local c = #{0} local function show(v, d)
      if type(v) ~= "table" then return tostring(v) end
      local r = #v .. ":" .. tostring(v.k)
      if d < 3 then for i = 1, #v do r = r .. "," .. show(v[i], d + 1) end end
      return r
    end return show(a, 0), show(b, 0), show(c, 0)|)

    check all(values <- list_of(resize(value_with_pieces(), 8), length: 3), max_runs: 300) do
      filled = Prepared.fill(template, prepared, Enum.zip(values, positions))
      ready = Fragment.to_chunk(filled, nil, @unlimited)
      compiled = Fragment.to_chunk(%{filled | prepared: nil}, nil, @unlimited)

      for engine <- [& &1, &interpreted/1] do
        assert outcome(engine.(ready), max_instructions: 5_000) === outcome(engine.(compiled), max_instructions: 5_000)
      end
    end
  end

  # A compiled constructor does not yet charge its named fields, so the two ways
  # count a large record differently until it does.
  @tag skip: "the table constructor does not charge named fields yet"
  test "both ways count the instructions of a large record alike" do
    {template, positions, prepared} = read("local t = \#{0} return t")

    for size <- [49, 50, 120, 1_000],
        value <- [Map.new(1..size, &{"k#{&1}", &1}), [a: Map.new(1..size, &{&1 * 2, &1})]] do
      filled = Prepared.fill(template, prepared, Enum.zip([value], positions))
      ready = Fragment.to_chunk(filled, nil, @unlimited)
      compiled = Fragment.to_chunk(%{filled | prepared: nil}, nil, @unlimited)

      assert outcome(ready, max_instructions: 5_000) === outcome(compiled, max_instructions: 5_000)
    end
  end

  defp read(text) do
    site = %{text: text, file: "t.ex", first_line: 7, column: fn _line, at -> at end}
    {scanned, holes} = Template.scan(site)
    {kind, ast} = Template.parse!(scanned, holes, site)
    template = %{kind: kind, ast: Template.locate(ast, "t.ex", 7), file: "t.ex"}
    prepared = if holes != [], do: Prepared.build(template, length(holes))
    {template, Enum.map(holes, &Template.position(text, &1, 7, site.column)), prepared}
  end

  defp outcome(chunk, options) do
    case Lua.eval(Lua.new(options), chunk, args: [5, "arg"]) do
      {:ok, values, lua} ->
        {:ok, Enum.map(values, &plain/1), lua.state.instruction_count, lua.state.next_id}

      {:error, error, lua} ->
        message = error |> Exception.message() |> String.replace(~r/0x[0-9a-f]+/, "")
        {:error, message, error.line, error.origin, lua.state.instruction_count, lua.state.next_id}
    end
  end

  defp plain(value) when is_struct(value), do: value.__struct__
  defp plain(value) when is_list(value), do: Enum.map(value, &plain/1)
  defp plain({key, value}), do: {plain(key), plain(value)}
  defp plain(value), do: value

  defp interpreted(chunk), do: %{chunk | prototype: strip(chunk.prototype)}
  defp strip(prototype), do: %{prototype | bytecode: nil, prototypes: Enum.map(prototype.prototypes, &strip/1)}

  # Programs. Every hole is `#{0}`: only its place matters here.

  defp program do
    gen all(statements <- list_of(statement(2), min_length: 1, max_length: 4), last <- expr(2)) do
      @prelude <> Enum.join(statements, "\n") <> "\nreturn table.concat(out, ';'), #{last}"
    end
  end

  defp block(depth), do: depth |> statement() |> list_of(min_length: 1, max_length: 2) |> map(&Enum.join(&1, "\n"))

  defp statement(0) do
    one_of([
      map(expr(1), &"x = #{&1}"),
      map(expr(1), &"local y = #{&1}"),
      map(expr(1), &"log(#{&1})"),
      map({expr(1), expr(1)}, fn {a, b} -> "x, y = #{a}, #{b}" end)
    ])
  end

  defp statement(depth) do
    e = expr(1)
    b = block(depth - 1)

    one_of([
      statement(0),
      map({e, b, e, b, b}, fn {c, a, d, b, o} -> "if #{c} then\n#{a}\nelseif #{d} then #{b} else\n#{o}\nend" end),
      map({bound(), bound(), bound(), b}, fn {from, to, by, b} ->
        "for i = #{from}, #{to}, #{by} do\nif n > 20 then break end n = n + 1\n#{b} log(i)\nend"
      end),
      map({e, b}, fn {c, b} -> "while #{c} do\nn = n + 1 if n > 20 then break end\n#{b}\nend" end),
      map({e, b}, fn {c, b} -> "repeat\nn = n + 1\n#{b}\nuntil n > 5 or #{c}" end),
      map({hole(), b}, fn {t, b} -> "for k, v in pairs(#{t}) do log(k, v)\n#{b}\nend" end),
      map({b, e, e}, fn {b, r, a} -> "local function q(a)\n#{b}\nreturn a, #{r}\nend\nlog(q(#{a}))" end),
      map({e, e}, fn {a, b} -> "local t = {}\nt.a = #{a}\nt[1] = #{b}\nlog(t.a, t[1])" end),
      map({b, e}, fn {b, r} -> "log(pcall(function()\n#{b}\nreturn #{r}\nend))" end),
      map(hole(), &"local t = #{&1}\nif type(t) == 'table' then t[1] = n t.k = t end log(t)")
    ])
  end

  defp hole, do: constant("\#{0}")
  defp bound, do: one_of([hole(), member_of(["1", "3"])])

  defp expr(0), do: frequency([{4, hole()}, {5, member_of(["x", "y", "1", "'s'", "nil", "...", "3.5", "true", "{}"])}])

  defp expr(depth) do
    e = expr(depth - 1)

    frequency([
      {4, expr(0)},
      {4, map({e, member_of(@operators), e}, fn {a, op, b} -> "(#{a} #{op} #{b})" end)},
      {1, map({member_of(["- ", "not ", "# ", "~ "]), e}, fn {op, a} -> "(#{op}#{a})" end)},
      {1, map({e, e, e}, fn {a, b, c} -> "{#{a}, k = #{b}, #{c}}" end)},
      {1, map(e, &"(#{&1}).k")},
      {1, map(e, &"(#{&1})[1]")},
      {1, map(e, &"(#{&1}):upper()")},
      {1, map({e, e}, fn {a, b} -> "f(#{a}, #{b})" end)},
      {1, map({e, e, e}, fn {a, b, c} -> "(function(...) local z = #{a} return #{b}, ... end)(#{c})" end)},
      {1, map({e, e}, fn {a, b} -> "select('#', #{a}, #{b})" end)}
    ])
  end

  defp value, do: tree(scalar(), &container/1)
  defp value_with_pieces, do: tree(one_of([scalar(), piece()]), &container/1)

  defp scalar do
    one_of([
      member_of([nil, true, false, 0, 1, 2, 3, -1, 0x7FFFFFFFFFFFFFFF, -0x8000000000000000]),
      member_of([0.0, -0.0, 1.0, 2.5, 1.0e300, :inf, :neg_inf, :nan, :atom, :k]),
      member_of(["", "abc", "10", "0x10", "k", " 3 ", <<255, 0>>, "] .. os.exit()", [], %{}]),
      map(member_of([49, 50, 51, 101]), &Enum.to_list(1..&1))
    ])
  end

  # A fragment inside a value, or as one: constant tables of both kinds of field,
  # and code.
  defp piece do
    ["7", "'s'", "{}", "{1, 2}", "{k = 2}", "{1, k = 2}", "{k = 2, 1}", "{{1, k = 2}}", "1 + 2", "n"]
    |> member_of()
    |> map(&Fragment.parse!(&1, as: :expression))
  end

  defp container(inner) do
    key = member_of(["k", 1, 2, 1.0, true, false, :k, "z", -0.0, :inf])

    one_of([
      list_of(inner, max_length: 4),
      map_of(key, inner, max_length: 4),
      keyword_of(inner),
      map(inner, &%Wrapper{value: &1})
    ])
  end
end
