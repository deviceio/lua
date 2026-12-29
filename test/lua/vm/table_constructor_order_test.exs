defmodule Lua.VM.TableConstructorOrderTest do
  @moduledoc """
  A table constructor evaluates its fields in the order written. A named or
  keyed field is stored at once, positional values are stored 50 at a time, and
  a call or `...` gives all its values only as the last field.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  # The top-level chunk runs in the interpreter, a function body in the dispatcher.
  @engines [interpreter: {"", ""}, dispatcher: {"local function f(...) ", " end return f(...)"}]

  @prelude """
  local log = {}
  local function t(x, v) log[#log + 1] = x if v == nil then return x end return v end
  local function none() end
  local function three() return 'x', 'y', 'z' end
  """

  defp run({before, after_}, body) do
    {results, _lua} = Lua.eval!(Lua.new(), before <> @prelude <> body <> after_)
    results
  end

  defp positional(range), do: Enum.map_join(range, "", &"#{&1},")

  test "compiling nested constructor keys takes time linear in their depth" do
    reductions = fn depth ->
      source = "return " <> String.duplicate("{[", depth) <> "1" <> String.duplicate("]=1}", depth)
      {:ok, ast} = Lua.Parser.parse(source)
      ast = Lua.AST.Ids.assign(ast)
      {:ok, scope} = Lua.Compiler.Scope.resolve(ast)

      {:reductions, before} = Process.info(self(), :reductions)
      {:ok, _prototype} = Lua.Compiler.Codegen.generate(ast, scope)
      {:reductions, later} = Process.info(self(), :reductions)
      later - before
    end

    # Eight times the depth: about 8 times the work when linear, 64 when quadratic.
    assert reductions.(8_000) < reductions.(1_000) * 24
  end

  for {engine, wrap} <- @engines do
    describe "#{engine}" do
      @wrap wrap

      test "a positional value wins over a keyed field with the same key" do
        assert run(@wrap, "return ({[1] = 'a', 'b'})[1], ({'b', [1] = 'a'})[1]") == ["b", "b"]
        assert run(@wrap, "return ({[2] = 'a', 'b', 'c'})[2], ({[1.0] = 'a', 'b'})[1]") == ["c", "b"]
      end

      test "a positional nil removes a keyed field with the same key" do
        body = "return ({[1] = 'a', nil})[1], ({[2] = 'a', nil, nil})[2], ({[1] = 'a', (none())})[1]"

        assert run(@wrap, body) == [nil, nil, nil]
      end

      test "a call or `...` that returns nothing leaves a keyed field alone" do
        assert run(@wrap, "return ({[1] = 'a', none()})[1]") == ["a"]
        assert run(@wrap, "local function f(...) return {[1] = 'a', ...} end return f()[1]") == ["a"]
      end

      test "a trailing call or `...` wins over a keyed field with the same key" do
        assert run(@wrap, "return ({[2] = 'a', three()})[2]") == ["y"]
        assert run(@wrap, "local function f(...) return {[2] = 'a', ...} end return f(1, 2)[2]") == [2]
      end

      test "a call or `...` before a keyed field gives one value" do
        assert run(@wrap, "local c = {three(), n = 1} return c[1], c[2]") == ["x", nil]
        assert run(@wrap, "local c = {three(), [9] = 1} return c[1], c[2]") == ["x", nil]

        body = "local function f(...) return {..., n = 1} end local c = f(1, 2) return c[1], c[2]"
        assert run(@wrap, body) == [1, nil]
      end

      test "fields are evaluated in the order written, a key before its value" do
        body = """
        local c = {t('p1'), [t('k1')] = t('v1'), t('p2'), n = t('v2'), [t('k2')] = t('v3'), t('p3')}
        return table.concat(log, ' '), c[1], c[2], c[3], c.k1, c.n, c.k2
        """

        assert run(@wrap, body) == ["p1 k1 v1 p2 v2 k2 v3 p3", "p1", "p2", "p3", "v1", "v2", "v3"]
      end

      test "a nil key stops the fields after it from being evaluated" do
        body = """
        local ok = pcall(function() return {t('a'), [none()] = t('b'), t('c')} end)
        return ok, table.concat(log, ' ')
        """

        assert run(@wrap, body) == [false, "a b"]
      end

      test "a keyed field after 50 positional values wins over them" do
        fifty = positional(1..50)

        for {fields, key, expected} <- [
              {"#{fifty} [1] = 'r'", 1, "r"},
              {"#{fifty} [50] = 'r'", 50, "r"},
              {"#{fifty} [1] = 'r', 51", 1, "r"},
              {"#{fifty} [1] = 'r', three()", 1, "r"},
              {"[1] = 'r', #{fifty}", 1, 1},
              {"#{positional(1..49)} [1] = 'r'", 1, 1},
              {"#{positional(1..49)} [1] = 'r', 50, 51", 1, 1},
              {"#{positional(1..99)} [51] = 'r', 100", 51, 51},
              {"#{positional(1..100)} [51] = 'r'", 51, "r"}
            ] do
          assert run(@wrap, "local c = {#{fields}} return c[#{key}]") == [expected], fields
        end
      end

      test "nested constructors follow the same order" do
        body = """
        local c = {[1] = {[1] = t('a'), t('b')}, {t('c'), n = {t('d'), [1] = t('e')}}}
        return table.concat(log, ' '), c[1][1], c[1].n[1]
        """

        assert run(@wrap, body) == ["a b c d e", "c", "d"]
      end

      test "a captured local used as a key is read when the field is stored" do
        body = """
        local k = 'a'
        local function get() return k end
        for _ = 1, 1 do
          local c = {[k] = (function() k = 'b' return 1 end)()}
          return c.a, c.b, get()
        end
        """

        assert run(@wrap, body) == [nil, 1, "b"]
      end

      property "a mixed constructor matches the reference model" do
        check all(fields <- fields(), tail <- tail(), max_runs: 200) do
          {table, order} = model(fields, tail)

          body = """
          local c = {#{source(fields, tail)}}
          local out = {}
          for k, v in pairs(c) do out[#out + 1] = tostring(k) .. '=' .. tostring(v) end
          table.sort(out)
          return table.concat(out, ' '), table.concat(log, ' ')
          """

          expected = table |> Enum.map(fn {k, v} -> "#{k}=#{v}" end) |> Enum.sort() |> Enum.join(" ")

          assert run(@wrap, body) == [expected, Enum.join(order, " ")]
        end
      end
    end
  end

  # Mostly short constructors, and some long enough to store a group or two
  # before their end.
  defp fields do
    frequency([
      {4, list_of(field(8), max_length: 10)},
      {1, list_of(field(110), min_length: 45, max_length: 130)}
    ])
  end

  defp field(keys) do
    value = frequency([{5, integer(1000..9999)}, {1, constant(nil)}])

    frequency([
      {3, tuple({constant(:positional), value})},
      {1, tuple({constant(:keyed), integer(1..keys), value})}
    ])
  end

  # The number of values a call written last returns, or nil for no such call.
  defp tail, do: one_of([constant(nil), integer(0..4)])

  # Every key and value is wrapped in `t`, which logs its field's position.
  defp source(fields, tail) do
    written =
      fields
      |> Enum.with_index(1)
      |> Enum.map(fn
        {{:positional, value}, i} -> expression("v#{i}", value)
        {{:keyed, key, value}, i} -> "[t('k#{i}', #{key})] = " <> expression("v#{i}", value)
      end)

    call =
      case tail do
        nil -> []
        count -> ["(function() t('tail') return #{Enum.map_join(1..count//1, ", ", &"#{-&1}")} end)()"]
      end

    Enum.join(written ++ call, ", ")
  end

  # `t` returns its label for a nil value, so nil is written as a second step.
  defp expression(label, nil), do: "(function() t('#{label}') return nil end)()"
  defp expression(label, value), do: "t('#{label}', #{value})"

  # The table the constructor makes and the order its expressions run in.
  defp model(fields, tail) do
    {table, held, offset, log} =
      fields
      |> Enum.with_index(1)
      |> Enum.reduce({%{}, [], 0, []}, fn
        {{:positional, value}, i}, {table, held, offset, log} ->
          held = held ++ [value]
          log = log ++ ["v#{i}"]

          if length(held) == 50,
            do: {store(table, held, offset), [], offset + 50, log},
            else: {table, held, offset, log}

        {{:keyed, key, value}, i}, {table, held, offset, log} ->
          {write(table, key, value), held, offset, log ++ ["k#{i}", "v#{i}"]}
      end)

    case tail do
      nil -> {store(table, held, offset), log}
      count -> {store(table, held ++ Enum.map(1..count//1, &(-&1)), offset), log ++ ["tail"]}
    end
  end

  defp store(table, values, offset) do
    values
    |> Enum.with_index(offset + 1)
    |> Enum.reduce(table, fn {value, key}, table -> write(table, key, value) end)
  end

  defp write(table, key, nil), do: Map.delete(table, key)
  defp write(table, key, value), do: Map.put(table, key, value)
end
