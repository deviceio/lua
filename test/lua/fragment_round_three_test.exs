defmodule Lua.FragmentRoundThreeTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Lua

  alias Lua.Fragment
  alias Lua.Fragment.Error
  alias Lua.Fragment.Prepared
  alias Lua.Fragment.Template
  alias Lua.Test.Encoder.Wrapper
  alias Lua.VM.Literal

  @unlimited %{max_source_bytes: :infinity, max_nesting_depth: :infinity}

  defp read(text) do
    site = %{text: text, file: "t.ex", first_line: 7, column: fn _line, at -> at end}
    {scanned, holes} = Template.scan(site)
    {kind, ast} = Template.parse!(scanned, holes, site)
    template = %{kind: kind, ast: Template.locate(ast, "t.ex", 7), file: "t.ex"}
    {template, Enum.map(holes, &Template.position(text, &1, 7, site.column)), Prepared.build(template, length(holes))}
  end

  defp scalar, do: one_of([constant(nil), boolean(), integer(), float(), string(:alphanumeric), constant("a\0b\"\n")])

  defp piece do
    member_of([
      ~LUA|1 + 1|,
      ~LUA|f(1)|,
      ~LUA|...|,
      ~LUA|{1, 2, k = 3}|,
      ~LUA|{1, ...}|,
      ~LUA|{[1] = 5, 6}|,
      ~LUA|{}|,
      ~LUA|function() return 4 end|,
      ~LUA|"text"|,
      ~LUA|nil|,
      ~LUA|(f(1))|,
      ~LUA|-2|
    ])
  end

  defp value do
    tree(frequency([{4, scalar()}, {1, piece()}]), fn inner ->
      one_of([
        list_of(inner, max_length: 5),
        map_of(string(:alphanumeric, min_length: 3), inner, max_length: 5),
        map_of(integer(1..60), inner, max_length: 5),
        map(list_of({member_of([:a, :b, :k, :end]), inner}, max_length: 4), & &1),
        map(inner, &%Wrapper{value: &1}),
        map(inner, &%Wrapper{value: [&1, %{k: &1}]}),
        map(inner, &%Wrapper{value: %Wrapper{value: &1}})
      ])
    end)
  end

  @show "local function f(a) return a, a end local function show(v, d) if type(v) ~= 'table' then return type(v) .. ':' .. ((type(v) == 'function') and 'f' or tostring(v)) end " <>
          "if d > 4 then return 'T' end local ks = {} for k in pairs(v) do ks[#ks + 1] = type(k) .. tostring(k) .. '=' .. show(v[k], d + 1) end table.sort(ks) return '{#' .. #v .. ' ' .. table.concat(ks, ',') .. '}' end\n"

  @tag timeout: 600_000
  property "pieces at any depth of a value fill alike in every place a value goes" do
    templates =
      for body <- [
            "return show(\#{0}, 0)",
            "local t = {\#{0}, \#{0}, k = \#{0}} return show(t, 0)",
            "return show({\#{0}}, 0), show({[\"z\"] = \#{0}}, 0)",
            "local function g(...) return select('#', ...) end return g(\#{0}, \#{0}), show(f(\#{0}), 0)",
            "local a, b = \#{0} return show(a, 0), show(b, 0)",
            "if \#{0} then return show(\#{0}, 0) end return 'no'"
          ],
          do: read(@show <> body)

    assert Enum.all?(templates, &elem(&1, 2))

    check all(
            {template, positions, prepared} <- member_of(templates),
            values <- list_of(resize(value(), 12), length: 4),
            max_runs: 3000
          ) do
      values = Enum.take(values, length(positions))

      fill = fn p ->
        try do
          {:ok, Prepared.fill(template, p, Enum.zip(values, positions))}
        rescue
          e -> {:raise, Exception.message(e)}
        end
      end

      with {:ok, filled} <- fill.(prepared) do
        compiled = Fragment.to_chunk(%{filled | prepared: nil}, nil, @unlimited)
        ready = Fragment.to_chunk(filled, nil, @unlimited)
        assert outcome(ready) === outcome(compiled)
        refute inspect(ready.prototype, limit: :infinity, printable_limit: :infinity) =~ "Lua.Fragment"
      end
    end
  end

  defp outcome(chunk) do
    case Lua.eval(Lua.new(max_instructions: 50_000), chunk, args: [5, "arg"]) do
      {:ok, v, lua} -> {:ok, v, lua.state.instruction_count, lua.state.next_id}
      {:error, e, lua} -> {:error, Exception.message(e), e.line, e.origin, lua.state.instruction_count}
    end
  end

  test "load refuses what is not a Lua value, at every place" do
    state = Lua.new().state

    bad = [
      {:a, 1},
      self(),
      make_ref(),
      :atom,
      %{a: 1},
      [1],
      fn -> 1 end,
      {:list, 5},
      {:list, [1], 2},
      {:record, %{}},
      {:lua_param, 0},
      {:tref, 1},
      <<1::1>>
    ]

    for b <- bad,
        spec <- [
          {:list, [b]},
          {:list, [1, {:list, [b]}]},
          {:record, [{"k", b}]},
          {:record, [{b, 1}]},
          {:record, [{"k", {:record, [{"j", b}]}}]}
        ] do
      assert_raise ArgumentError, ~r/not a Lua value/, fn -> Literal.load(spec, state, 0) end
    end
  end

  # Fails at e426ae3: the time grows with the square of the number of calls.
  test "printing calls with two arguments takes time in step with their number" do
    time = fn count ->
      chain = Enum.reduce(1..count, ~LUA|o|, fn _, chain -> ~LUA|#{chain}:m(1, 2)| end)
      runs = for _ <- 1..3, do: elem(:timer.tc(Fragment, :to_source, [chain]), 0)
      Enum.min(runs)
    end

    # Ten times the calls: about 10 times the time, or 100 when it is quadratic.
    assert time.(20_000) < 40 * time.(2_000)
  end

  # Fails at e426ae3: the script's own string is changed with the chunk name.
  test "labelling a prepared template leaves its strings alone" do
    compile = fn text ->
      code =
        ~S'defmodule Labelled#{N} do import Lua; def t(v), do: ~LUA|local a = "TEXT" return #{v}, a| end'
        |> String.replace(~S"#{N}", to_string(System.unique_integer([:positive])))
        |> String.replace("TEXT", text)

      [{module, _}] = Code.compile_string(code, "same.ex")
      module.t(1)
    end

    name = Fragment.to_chunk(compile.("text"), nil, @unlimited).prototype.source
    template = compile.(name)

    assert Fragment.prepared?(template)
    assert {[1, ^name], _} = Lua.eval!(template)
    assert {[1, ^name], _} = Lua.eval!(Fragment.label(template, "step"))
  end

  # Fails at e426ae3: the message blames the hole, which is where a value goes.
  test "the p modifier gives the compile error when that is the reason" do
    code = ~S'defmodule WrongGoto do import Lua; def t(v), do: ~LUA|goto done return #{v}|p end'
    error = assert_raise Lua.CompilerException, fn -> Code.compile_string(code, "w.ex") end
    assert Exception.message(error) =~ "no visible label 'done'"
  end

  test "a chunk which was held to being prepared says it is" do
    assert Fragment.prepared?(~LUA|return 1|p)
    refute Fragment.prepared?(~LUA|1 + 1|)
  end

  test "a program which would take too much memory is refused" do
    doubled =
      Enum.reduce(1..30, ~LUA|a|, fn _, piece -> ~LUA|#{piece} + #{piece}| end)

    assert_raise Error, ~r/the program is too large/, fn -> Fragment.to_source(doubled) end
    assert_raise Error, ~r/the program is too large/, fn -> Fragment.label(doubled, "step") end
  end

  test "a chunk's name does not change with the folder outside the project it was built in" do
    names =
      for root <- ["/home/a/app", "/srv/build/app"] do
        module = Module.concat(__MODULE__, "Named#{System.unique_integer([:positive])}")

        Code.compile_string(
          "defmodule #{inspect(module)} do\n  import Lua\n  def run, do: ~LUA|local v = \#{1} return v|\nend",
          root <> "/lib/m.ex"
        )

        Fragment.to_chunk(module.run(), nil, @unlimited).prototype.source
      end

    assert [<<"template-", _::binary>> = name, name] = names
  end
end
