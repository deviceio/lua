defmodule Lua.FragmentPreparedTest do
  @moduledoc """
  A template whose holes all take values is compiled with its module. Running it
  is to be the same as filling the template and compiling that.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Lua, only: [sigil_LUA: 2]

  alias Lua.Fragment

  @unlimited %{max_source_bytes: :infinity, max_nesting_depth: :infinity}

  defp templates(a, b) do
    [
      ~LUA|return #{a}, #{b}|,
      ~LUA|return (#{a}), #{b} == #{a}|,
      ~LUA|local x = #{a}
           return x == #{b}|,
      ~LUA|local x = ...
           return x == #{a}, x ~= #{b}|,
      ~LUA|return {#{a}, key = #{b}, [1 + 1] = #{a}}|,
      ~LUA|return function() return #{a}, function() return #{b} end end|,
      ~LUA|if #{a} then return #{b} elseif #{b} then return #{a} end
           return "neither"|,
      ~LUA|local t = {}
           t.x = #{a}
           t[1] = #{b}
           return t.x, t[1]|,
      ~LUA|return pcall(function() return #{a} + 1 end)|,
      ~LUA|return pcall(function() return #{a} < #{b} end)|,
      ~LUA|return pcall(function() local x = 1 return x - #{a}, x * #{b}, x <= #{a} end)|,
      ~LUA|return pcall(function() return (#{a}).field end)|,
      ~LUA|return select("#", #{a}), type(#{b}), not #{a}, #{a} or #{b}, #{a} and #{b}|,
      ~LUA|for i = 1, 3 do if i == #{a} then return i end end
           goto done
           ::done::
           return #{b}|
    ]
  end

  defp value do
    one_of([
      constant(nil),
      boolean(),
      integer(),
      float(),
      string(:printable, max_length: 8),
      binary(max_length: 8),
      list_of(integer(), max_length: 3),
      member_of([:inf, :neg_inf, :nan, :atom])
    ])
  end

  defp outcome(chunk) do
    {values, _lua} = Lua.eval!(Lua.new(), chunk, decode: false)

    Enum.map(values, fn
      value when is_tuple(value) or is_struct(value) -> :reference
      value -> value
    end)
  rescue
    error in [Lua.RuntimeException] -> {:error, Exception.message(error), error.line}
  end

  property "a prepared template runs as the filled one does" do
    check all(a <- value(), b <- value()) do
      for fragment <- templates(a, b) do
        prepared = Fragment.to_chunk(fragment, nil, @unlimited)
        filled = Fragment.to_chunk(%{fragment | prepared: nil}, nil, @unlimited)

        assert outcome(prepared) === outcome(filled)
      end
    end
  end

  test "the templates above are prepared" do
    assert Enum.all?(templates(1, "a"), & &1.prepared)
  end

  # Everything a program can see of what it returned.
  defp contents(fragment_or_chunk, lua) do
    {values, _lua} = Lua.eval!(lua, fragment_or_chunk)
    values
  end

  defp both(fragment, opts) do
    prepared = Fragment.to_chunk(fragment, nil, @unlimited)
    filled = Fragment.to_chunk(%{fragment | prepared: nil}, nil, @unlimited)

    for chunk <- [prepared, interpreted(prepared), filled, interpreted(filled)] do
      try do
        {:ok, contents(chunk, Lua.new(opts))}
      rescue
        error in [Lua.RuntimeException] -> {:error, Exception.message(error)}
      end
    end
  end

  # The same program, run by the interpreter and not the dispatcher.
  defp interpreted(%Lua.Chunk{prototype: prototype} = chunk), do: %{chunk | prototype: strip(prototype)}

  defp strip(prototype), do: %{prototype | bytecode: nil, prototypes: Enum.map(prototype.prototypes, &strip/1)}

  defp same!(fragment, opts \\ []) do
    [first | rest] = both(fragment, opts)
    for other <- rest, do: assert(other === first)
    first
  end

  defp tables do
    tree(one_of([constant(nil), boolean(), integer(), float(), string(:printable, max_length: 4)]), fn inner ->
      one_of([
        list_of(inner, max_length: 4),
        map_of(string(:alphanumeric, min_length: 1, max_length: 4), inner, max_length: 4)
      ])
    end)
  end

  property "a table in a hole runs as the constructor it stands for does" do
    check all(t <- filter(tables(), &(is_list(&1) or is_map(&1)))) do
      same!(~LUA"""
      local t, keys = #{t}, {}
      for k, v in pairs(t) do keys[#keys + 1] = k end
      return #t, keys, t, select("#", table.unpack(t))
      """)
    end
  end

  test "tables of every shape are prepared" do
    for t <- [[], %{}, [1, nil, 3], [nil], Enum.to_list(1..173), %{"a" => %{"b" => [1, [2]]}}, [:atom, :inf]] do
      fragment = ~LUA|local t = #{t} return #t, t, next(t)|
      assert fragment.prepared
      assert {:ok, _values} = same!(fragment)
    end
  end

  test "each run of the constructor makes a new table" do
    t = %{"seen" => [0]}
    assert ~LUA|return #{t}|.prepared

    assert {:ok, [false, false, 1, 1, 1]} =
             same!(~LUA"""
             local made = {}
             for i = 1, 3 do
               local t = #{t}
               t.seen[1] = t.seen[1] + 1
               made[i] = t
             end
             return made[1] == made[2], made[1].seen == made[2].seen,
                    made[1].seen[1], made[2].seen[1], made[3].seen[1]
             """)

    assert {:ok, [false, false]} = same!(~LUA|local a, b = #{t}, #{t} return a == b, a.seen == b.seen|)
  end

  test "tables made this way live through collections" do
    t = %{"a" => [%{"b" => [1, 2, 3]}]}

    assert {:ok, [60_000]} =
             same!(~LUA"""
             local held, sum = #{t}, 0
             for i = 1, 10000 do
               local t = #{t}
               sum = sum + t.a[1].b[3] + held.a[1].b[3]
             end
             return sum
             """)
  end

  test "a table costs the instruction budget what its constructor does" do
    long = Enum.to_list(1..500)
    nested = [long, %{"k" => long}]

    for t <- [long, nested], budget <- [1, 10, 50, 100, 500, 1_000, 1_500, 2_000, 5_000] do
      same!(~LUA|local t = #{t} for i = 1, 20 do end return #t|, max_instructions: budget)
    end
  end

  # An instruction that holds its constant cannot hold a table, so a template
  # that compares with one is compiled when filled. The result is the same.
  test "a table that the template uses in an expression" do
    t = [1]
    refute ~LUA|local u = ... return u == #{t}|.prepared
    same!(~LUA|return pcall(function() return -#{t} end)|)
    same!(~LUA|return pcall(function() return #{t} + 1 end)|)
    same!(~LUA|local u = #{t} return u == #{t}, not #{t}, #{t} and 1|)
  end

  test "a value that holds code is compiled with the template" do
    a = [~LUA|1 + 1|, 2]
    fragment = ~LUA|return #{a}|

    refute fragment.prepared
    assert {[[{1, 2}, {2, 2}]], _lua} = Lua.eval!(Lua.new(), fragment)
  end

  test "a hole that does not take a value is not prepared" do
    name = "x"
    refute ~LUA|local #{name} = 1|.prepared
    refute ~LUA|#{name} = 1|.prepared
    refute ~LUA|return t[#{name}]|.prepared
    refute ~LUA|return {[#{name}] = 1}|.prepared
    piece = ~LUA|return 1|
    refute ~LUA|#{piece}|.prepared
  end

  test "a labelled piece keeps its label" do
    a = 1
    piece = Fragment.label(~LUA|error("no " .. #{a})|, "check")

    assert_raise Lua.RuntimeException, ~r/check/, fn -> Lua.eval!(Lua.new(), piece) end
  end

  test "the state's limits hold for a prepared template" do
    a = 1
    fragment = ~LUA|return function() return function() return #{a} end end|

    assert_raise Lua.CompilerException, fn -> Lua.eval!(Lua.new(max_nesting_depth: 2), fragment) end
    assert_raise Lua.CompilerException, fn -> Lua.eval!(Lua.new(max_source_bytes: 8), fragment) end
  end

  test "a label, or a list of one piece, keeps a template prepared" do
    a = 1

    piece = ~LUA"""
    local x = #{a}
    error("no " .. x)
    """

    for wrapped <- [Fragment.label(piece, "check"), [piece], Fragment.label([piece], "check")] do
      assert Fragment.prepared?(wrapped)
    end

    error = assert_raise Lua.RuntimeException, fn -> Lua.eval!(Lua.new(), Fragment.label(piece, "check")) end
    assert %{label: "check"} = error.origin

    inner = piece |> Fragment.label("inner") |> Fragment.label("outer")
    error = assert_raise Lua.RuntimeException, fn -> Lua.eval!(Lua.new(), inner) end
    assert %{label: "inner"} = error.origin

    refute Fragment.prepared?([piece, piece])
  end

  test "a byte limit which the program is well within does not compile it again" do
    name = String.duplicate("\n\0", 40)
    piece = ~LUA|return f(#{name}, {#{name}, -1.5e300}, "x", "y")|
    exact = byte_size(Fragment.to_source(piece))

    for limit <- [exact - 1, exact, 100_000] do
      limits = %{@unlimited | max_source_bytes: limit}

      if limit < exact do
        assert_raise Lua.CompilerException, fn -> Fragment.to_chunk(piece, nil, limits) end
      else
        assert %Lua.Chunk{} = Fragment.to_chunk(piece, nil, limits)
      end
    end
  end

  property "the bound on a prepared template's text is never under its length" do
    check all(a <- value(), b <- value()) do
      for fragment <- templates(a, b), Fragment.prepared?(fragment) do
        length = byte_size(Fragment.to_source(fragment))

        assert_raise Lua.CompilerException, fn ->
          Fragment.to_chunk(fragment, nil, %{@unlimited | max_source_bytes: length - 1})
        end
      end
    end
  end

  test "the p modifier takes a template which is compiled with its module" do
    a = 1
    assert Fragment.prepared?(~LUA|return #{a}|p)
    assert %Lua.Chunk{} = ~LUA"return 1"p

    for code <- [~S|return t.#{"a"}|, ~S|return t[#{1}]|, ~S|#{[]}|, ~S|break #{1}|] do
      module = "defmodule NotPrepared do\n  import Lua\n  def run, do: ~LUA|#{code}|p\nend"

      assert_raise Lua.CompilerException, fn -> Code.compile_string(module) end
    end
  end
end
