defmodule Lua.VM.ComparisonMetamethodTest do
  @moduledoc """
  Pins Lua 5.3 §2.4: the result of `__eq`, `__lt` and `__le` is converted to a
  boolean, in both engines and in `table.sort`'s default order.
  """

  use ExUnit.Case, async: true

  alias Lua.VM.State

  # A function containing `and`/`or` is left to the interpreter.
  @engines [compiled: "", interpreted: "local _ = true and nil"]

  # Metamethod body, and the boolean Lua makes of what it returns.
  @returns [
    {"return 1", true},
    {"return 0", true},
    {"return 'x'", true},
    {"return {}", true},
    {"return false", false},
    {"return nil", false},
    {"", false},
    {"return 1, false", true},
    {"return nil, true", false}
  ]

  defp run!(body, engine) do
    code = """
    function subject()
      #{@engines[engine]}
      #{body}
    end
    return subject()
    """

    {results, lua} = Lua.eval!(Lua.new(), code)

    tag = if engine == :compiled, do: :compiled_closure, else: :lua_closure
    assert {^tag, _, _} = State.get_global(lua.state, "subject")

    results
  end

  defp objects(metamethods, body) do
    """
    local function mm() #{body} end
    local mt = {#{Enum.map_join(metamethods, ", ", &"#{&1} = mm")}}
    local p, q = setmetatable({}, mt), setmetatable({}, mt)
    """
  end

  for {engine, _} <- @engines, {body, expected} <- @returns do
    describe "#{engine}: metamethod doing `#{body}`" do
      test "every comparison operator yields a boolean" do
        code =
          objects(["__eq", "__lt", "__le"], unquote(body)) <>
            """
            return p == q, p ~= q, p < q, p <= q, p > q, p >= q,
                   p < 1, p <= 1, p > 1, p >= 1, 1 < p, 1 <= p
            """

        t = unquote(expected)
        assert run!(code, unquote(engine)) == [t, not t] ++ List.duplicate(t, 10)
      end

      test "comparisons used as conditions follow the boolean" do
        code =
          objects(["__eq", "__lt", "__le"], unquote(body)) <>
            """
            local r = {false, false, false, false, false, false}
            if p == q then r[1] = true end
            if p ~= q then r[2] = true end
            if p < q then r[3] = true end
            if p <= q then r[4] = true end
            if p > q then r[5] = true end
            if p >= q then r[6] = true end
            return r[1], r[2], r[3], r[4], r[5], r[6]
            """

        t = unquote(expected)
        assert run!(code, unquote(engine)) == [t, not t, t, t, t, t]
      end

      test "<= falling back to __lt negates the boolean" do
        code = objects(["__lt"], unquote(body)) <> "return p <= q, p >= q, p <= 1, 1 >= p"

        assert run!(code, unquote(engine)) == List.duplicate(not unquote(expected), 4)
      end

      test "rawequal ignores __eq" do
        code = objects(["__eq"], unquote(body)) <> "return rawequal(p, q), rawequal(p, p)"

        assert run!(code, unquote(engine)) == [false, true]
      end
    end
  end

  for {engine, _} <- @engines do
    describe "#{engine}: table.sort without a comparator" do
      for {name, lt} <- [
            boolean: "return a.v < b.v",
            number_or_nothing: "if a.v < b.v then return 1 end",
            string_or_false: "if a.v < b.v then return 'y' end return false"
          ] do
        test "orders by __lt returning #{name}" do
          code = """
          local mt = {__lt = function(a, b) #{unquote(lt)} end}
          local t = {}
          for i, v in ipairs({3, 1, 2, 5, 4}) do t[i] = setmetatable({v = v}, mt) end
          table.sort(t)
          return t[1].v, t[2].v, t[3].v, t[4].v, t[5].v
          """

          assert run!(code, unquote(engine)) == [1, 2, 3, 4, 5]
        end
      end

      test "orders by __lt behind a metatable on the sorted table" do
        code = """
        local mt = {__lt = function(a, b) return a.v < b.v end}
        local t = setmetatable({}, {})
        for i, v in ipairs({2, 3, 1}) do t[i] = setmetatable({v = v}, mt) end
        table.sort(t)
        return t[1].v, t[2].v, t[3].v
        """

        assert run!(code, unquote(engine)) == [1, 2, 3]
      end

      test "raises for tables without __lt" do
        assert_raise Lua.RuntimeException, ~r/attempt to compare table with table/, fn ->
          run!("table.sort({{}, {}})", unquote(engine))
        end
      end
    end
  end
end
