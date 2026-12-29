defmodule Lua.APITypesTest do
  use ExUnit.Case, async: true

  doctest Lua.API, only: [check_returns!: 3]

  defmodule Overloads do
    @moduledoc false
    use Lua.API, scope: "over"

    @lua args: [a: :integer], returns: [:integer]
    deflua(f(a), do: a)

    @lua args: [a: :integer, b: :integer, c: {:optional, :string}], returns: [:string]
    deflua(f(a, b, c), do: "#{a} #{b} #{inspect(c)}")
  end

  defmodule Dotted do
    @moduledoc false
    use Lua.API

    @lua args: [], returns: [:integer]
    deflua(value(), do: 1)
  end

  defmodule Shapes do
    @moduledoc false
    use Lua.API, scope: "shapes"

    @lua args: [a: :integer, b: :integer]
    deflua(pair(a, b \\ 2), do: [a, b])

    @lua args: [options: %{callback: :function}]
    deflua(required_callback(options), do: options)

    @lua args: [options: %{name: :string, callback: {:optional, :function}}]
    deflua(optional_callback(options), do: options)

    @lua args: [callbacks: {:list, :function}]
    deflua(callbacks(callbacks), do: callbacks)

    @lua args: [t: :table], returns: [%{self: %{missing: :integer}}]
    deflua(same(t), do: [t])
  end

  describe "arguments of several arities" do
    setup do
      %{lua: Lua.load_api(Lua.new(), Overloads)}
    end

    test "results are checked against the arity called", %{lua: lua} do
      assert {[1], _} = Lua.API.check_returns!(lua, "over.f", [1])
      assert {["1 2 \"x\""], _} = Lua.API.check_returns!(lua, "over.f", [1, 2, "x"])
    end

    test "an optional argument at the end may be left out", %{lua: lua} do
      assert {["1 2 nil"], _} = Lua.eval!(lua, "return over.f(1, 2)")
      assert {["1 2 nil"], _} = Lua.API.check_returns!(lua, "over.f", [1, 2])
    end
  end

  test "a nil too many is still too many" do
    lua = Lua.load_api(Lua.new(), Shapes)

    assert_raise Lua.RuntimeException, ~r/expected 1 or 2 arguments, got 3/, fn ->
      Lua.eval!(lua, "return shapes.pair(1, 2, nil)")
    end
  end

  test "a tool schema never asks for a function" do
    docs = Map.new(Lua.API.docs(Shapes), &{&1.name, Lua.Doc.tool_schema(&1)})

    assert docs["shapes.required_callback"] == nil
    assert docs["shapes.callbacks"] == nil

    assert docs["shapes.optional_callback"].input_schema.properties["options"] == %{
             type: "object",
             properties: %{"name" => %{type: "string"}},
             required: ["name"]
           }
  end

  test "a result which contains itself is checked all the way down" do
    lua = Lua.load_api(Lua.new(), Shapes)
    {[ref], lua} = Lua.eval!(lua, "local t = {} t.self = t return t", decode: false)

    assert_raise RuntimeError, "shapes.same: result #1.self.missing: integer expected, got nil", fn ->
      Lua.API.check_returns!(lua, "shapes.same", [ref])
    end
  end

  test "a list of keys is not split at its dots" do
    lua = Lua.load_api(Lua.new(), Dotted, scope: ["a.b"])

    assert {[1], _} = Lua.API.check_returns!(lua, ["a.b", "value"], [])
  end

  defmodule Pages do
    @moduledoc false
    use Lua.API, scope: "docs"

    @doc "Finds pages whose title contains `query`."
    @lua args: [
           query: :string,
           limit: {:integer, doc: "How many pages at most."},
           sort: {:enum, ["title", "newest"]}
         ],
         returns: [{:list, %{title: :string, path: :string}}]
    deflua(search(query, limit \\ 10, sort \\ "title"), do: [[query, limit, sort]])

    @lua args: [n: :integer, x: :number, b: :boolean, t: :table, f: :function, a: :any]
    deflua(kinds(n, x, b, t, f, a), do: [n, x, b, t, f, a])

    @lua args: [name: :string, title: {:optional, :string}]
    deflua(rename(name, title), do: [name, title])

    @lua args: [name: {:optional, :string}, count: :integer]
    deflua(pad(name \\ "anon", count), do: [name, count])

    @lua args: [value: :integer]
    deflua(half(0), do: [0])
    deflua(half(n), do: [div(n, 2)])

    @variadic true
    @lua args: [numbers: :number], returns: [:number]
    deflua(sum(numbers), do: [Enum.sum(numbers)])

    @lua args: [key: :string]
    deflua bump(key), state do
      {[key], state}
    end

    @lua args: []
    deflua(now(), do: [1])

    @lua args: [side: :number]
    deflua(area(side), do: [side * side])
    @lua args: [width: :number, height: :number]
    deflua(area(width, height), do: [width * height])

    deflua(plain(a), do: [a])
  end

  defmodule NoDocs do
    @moduledoc false
    use Lua.API, docs: false

    @lua args: [n: :integer]
    deflua(twice(n), do: [n * 2])
  end

  setup_all do
    %{lua: Lua.load_api(Lua.new(), Pages)}
  end

  defp run(lua, code) do
    {results, _lua} = Lua.eval!(lua, code)
    results
  end

  defp error(lua, code) do
    assert [false, message] = run(lua, "return pcall(function() #{code} end)")
    message
  end

  describe "arguments" do
    test "pass when they are as declared", %{lua: lua} do
      assert run(lua, ~s|return docs.search("a")|) == [[{1, "a"}, {2, 10}, {3, "title"}]]
    end

    test "name the function, position, argument and both types", %{lua: lua} do
      assert error(lua, ~s|docs.search("a", "5")|) =~
               ~s|bad argument #2 to 'docs.search' (limit: integer expected, got "5")|

      assert error(lua, ~s|docs.search("a", 1, "oldest")|) =~
               ~s|bad argument #3 to 'docs.search' (sort: "title"\|"newest" expected, got "oldest")|

      assert error(lua, ~s|docs.search()|) =~ "bad argument #1 to 'docs.search' (query: string expected, got nil)"
      assert error(lua, ~s|docs.search(nil, 2)|) =~ "(query: string expected, got nil)"
      assert error(lua, ~s|docs.search({})|) =~ "(query: string expected, got table)"
      assert error(lua, ~s|docs.search(print)|) =~ "got function)"
      assert error(lua, ~s|docs.search(1.5)|) =~ "got 1.5)"
    end

    test "point at the line of the script", %{lua: lua} do
      error = assert_raise Lua.RuntimeException, fn -> Lua.eval!(lua, "\n\ndocs.search(1)") end
      assert error.line == 3
      assert Exception.message(error) =~ "bad argument #1 to 'docs.search'"
    end

    test "quote a long or binary string briefly", %{lua: lua} do
      assert error(lua, ~s|docs.search("a", string.rep("x", 100))|) =~ ~s|got "#{String.duplicate("x", 32)}"...)|
      assert error(lua, ~s|docs.search("a", "\\255")|) =~ "got a string)"
    end

    test "take each kind of value", %{lua: lua} do
      assert [5, 1.5, true, _, _, 0] = run(lua, "return docs.kinds(5.0, 1.5, true, {}, print, 0)")
      assert [_, _, _, _, _, "x"] = run(lua, "return docs.kinds(1, 1/0, false, {}, function() end, 'x')")

      for {code, expected} <- [
            {"1.5, 1, true, {}, print, 1", "n: integer expected, got 1.5"},
            {"2^63, 1, true, {}, print, 1", "n: integer expected"},
            {"1, '1', true, {}, print, 1", "x: number expected"},
            {"1, 1, 0, {}, print, 1", "b: boolean expected"},
            {"1, 1, true, 'x', print, 1", "t: table expected"},
            {"1, 1, true, {}, {}, 1", "f: function expected"},
            {"1, 1, true, {}, print", "a: any expected, got nil"}
          ] do
        assert error(lua, "docs.kinds(#{code})") =~ expected
      end
    end

    test "a trailing nil takes the default, as leaving it out does", %{lua: lua} do
      assert run(lua, "return docs.search('a', nil)") == run(lua, "return docs.search('a')")
      assert run(lua, "return docs.search('a', nil, nil)") == run(lua, "return docs.search('a')")
      assert error(lua, "docs.search('a', nil, 'title')") =~ "(limit: integer expected, got nil)"
    end

    test "an optional one may be nil or left out", %{lua: lua} do
      assert run(lua, "return docs.rename('a')") == ["a", nil]
      assert run(lua, "return docs.rename('a', nil)") == ["a", nil]
      assert error(lua, "docs.rename('a', 1)") =~ "(title: string or nil expected, got 1)"
    end

    test "a default before a required argument is filled from the left", %{lua: lua} do
      assert run(lua, "return docs.pad(3)") == ["anon", 3]
      assert run(lua, "return docs.pad('b', 3)") == ["b", 3]
      assert error(lua, "docs.pad('b')") =~ "bad argument #1 to 'docs.pad' (count: integer expected"
    end

    test "are checked for every clause of a function", %{lua: lua} do
      assert run(lua, "return docs.half(0), docs.half(8.0)") == [0, 4]
      assert error(lua, "docs.half('8')") =~ "(value: integer expected"
    end

    test "are each checked when the function is variadic", %{lua: lua} do
      assert run(lua, "return docs.sum(1, 2, 3)") == [6]
      assert run(lua, "return docs.sum()") == [0]
      assert error(lua, "docs.sum(1, 'two')") =~ "bad argument #2 to 'docs.sum' (numbers: number expected"
    end

    test "pick the declaration for the number of them", %{lua: lua} do
      assert run(lua, "return docs.area(2), docs.area(2, 3)") == [4, 6]
      assert error(lua, "docs.area('2')") =~ "(side: number expected"
      assert error(lua, "docs.area(2, '3')") =~ "(height: number expected"
    end

    test "are counted without the state", %{lua: lua} do
      assert run(lua, "return docs.bump('a')") == ["a"]
      assert error(lua, "docs.bump()") =~ "(key: string expected, got nil)"
    end

    test "too many are still the error for the number of arguments", %{lua: lua} do
      assert error(lua, "docs.search('a', 1, 'title', 4)") =~ "arguments, got 4"
      assert error(lua, "docs.now(1)") =~ "arguments, got 1"
    end

    test "are left alone without a declaration", %{lua: lua} do
      assert run(lua, "return docs.plain('a')") == ["a"]
    end

    test "are checked with docs: false too" do
      lua = Lua.load_api(Lua.new(), NoDocs)
      assert run(lua, "return twice(2)") == [4]
      assert error(lua, "twice('2')") =~ "bad argument #1 to 'twice' (n: integer expected"
    end
  end

  describe "a declaration which is wrong stops the compile" do
    defp compile_error(body) do
      module = "Lua.APITypesTest.Bad#{System.unique_integer([:positive])}"

      assert_raise CompileError, fn ->
        Code.compile_string("defmodule #{module} do\nuse Lua.API\n#{body}\nend")
      end
    end

    test "for each kind of mistake" do
      for {body, message} <- [
            {"@lua args: [b: :string]\ndeflua f(a), do: [a]", "must name the arguments"},
            {"@lua args: [a: :string]\ndeflua f(a, b), do: [a, b]", "which are (a, b), got (a)"},
            {"@lua returns: []\ndeflua f(a), do: [a]", "must name the arguments"},
            {"@lua args: [a: :text]\ndeflua f(a), do: [a]", "unknown type :text"},
            {"@lua args: [a: {:enum, [:x]}]\ndeflua f(a), do: [a]", "unknown type {:enum, [:x]}"},
            {"@lua arg: [a: :string]\ndeflua f(a), do: [a]", "takes :args and :returns"},
            {"@lua args: [:a]\ndeflua f(a), do: [a]", "is a list of `name: type`"},
            {"@lua args: [], returns: :string\ndeflua f(), do: []", ":returns is a list"},
            {"@lua args: [a: :any]\ndeflua f(1 = a), do: [a]\n@lua args: [a: :any]\ndeflua f(a), do: [a]",
             "two @lua lines"},
            {"deflua f(), do: []\n@lua args: []", "has no deflua below it"}
          ] do
        assert compile_error(body).description =~ message
      end
    end

    test "but another use of @lua is left alone" do
      assert [_ | _] =
               Code.compile_string("""
               defmodule Lua.APITypesTest.OwnAttribute do
                 use Lua.API
                 @lua "return 1"
                 def script, do: @lua
                 deflua f(a), do: [a]
               end
               """)
    end
  end

  describe "Lua.Doc" do
    test "has the types, per signature" do
      [search] = Enum.filter(Lua.API.docs(Pages), &(&1.name == "docs.search"))
      assert [signature] = search.signatures
      assert [query, limit, %{type: {:enum, _}}] = signature.params
      assert query == %{name: "query", type: :string, doc: nil, optional?: false}
      assert %{type: :integer, doc: "How many pages at most.", optional?: true} = limit
      assert [%{type: {:list, %{title: :string}}, doc: nil}] = signature.returns

      area = Enum.find(Lua.API.docs(Pages), &(&1.name == "docs.area"))
      assert [%{params: [%{name: "side"}]}, %{params: [%{name: "width"}, %{name: "height"}]}] = area.signatures
    end

    test "describes a variadic function by :varargs" do
      sum = Enum.find(Lua.API.docs(Pages), &(&1.name == "docs.sum"))
      assert [%{params: [], varargs: %{name: "numbers", type: :number}}] = sum.signatures
    end

    test "is as it was without a declaration" do
      plain = Enum.find(Lua.API.docs(Pages), &(&1.name == "docs.plain"))
      assert plain.signatures == [%{signature: "docs.plain(a)", params: [%{name: "a", optional?: false}]}]
    end
  end

  describe "Lua.Doc.tool_schema/1" do
    defmodule Search do
      @moduledoc false
      use Lua.API, scope: "docs"

      @doc "Finds pages whose title contains `query`."
      @lua args: [
             query: :string,
             limit: {:integer, doc: "How many pages at most."},
             tags: {:optional, {:list, :string}},
             where: %{path: :string, depth: {:optional, :integer}}
           ]
      deflua(search(query, limit, tags, where), do: [query, limit, tags, where])
    end

    test "turns Lua.docs/1 into a JSON Schema" do
      lua = Lua.load_api(Lua.new(), Search)
      doc = Enum.find(Lua.docs(lua), &(&1.name == "docs.search"))

      assert Lua.Doc.tool_schema(doc) == %{
               name: "docs_search",
               description: "Finds pages whose title contains `query`.",
               input_schema: %{
                 type: "object",
                 properties: %{
                   "query" => %{type: "string"},
                   "limit" => %{type: "integer", description: "How many pages at most."},
                   "tags" => %{type: "array", items: %{type: "string"}},
                   "where" => %{
                     type: "object",
                     properties: %{"path" => %{type: "string"}, "depth" => %{type: "integer"}},
                     required: ["path"]
                   }
                 },
                 required: ["query", "limit", "where"]
               }
             }
    end

    test "is nil when the arguments cannot be described" do
      docs = Map.new(Lua.API.docs(Pages), &{&1.name, &1})

      for name <- ["docs.plain", "docs.area", "docs.kinds"] do
        assert Lua.Doc.tool_schema(docs[name]) == nil
      end

      assert %{input_schema: %{properties: %{}, required: []}} = Lua.Doc.tool_schema(docs["docs.now"])
      assert %{input_schema: %{properties: %{"numbers" => %{type: "array"}}}} = Lua.Doc.tool_schema(docs["docs.sum"])
    end
  end

  describe "help" do
    test "shows the types as text", %{lua: lua} do
      lua = Lua.load_api(lua, Lua.API.Help)

      assert run(lua, """
             local sig = help.get("docs.search").signatures[1]
             return sig.params[1].type, sig.params[2].doc, sig.params[3].type, sig.returns[1]
             """) == ["string", "How many pages at most.", ~s|"title"\|"newest"|, "{path: string, title: string}[]"]

      assert run(
               lua,
               ~s|return help.get("docs.sum").signatures[1].varargs.type, help.get("docs.plain").signatures[1].returns|
             ) ==
               ["number", nil]
    end
  end

  describe "Lua.API.check_returns!/3" do
    defmodule Results do
      @moduledoc false
      use Lua.API, scope: "r"

      @lua args: [kind: :string],
           returns: [{:list, %{title: :string, size: {:optional, :integer}}}, {:optional, :boolean}]
      deflua get(kind) do
        case kind do
          "ok" -> [[%{title: "a", size: 2}, %{title: "b", extra: 1}]]
          "empty" -> [[], true]
          "field" -> [[%{title: "a"}, %{size: 1}]]
          "list" -> [%{a: 1}]
          "many" -> [[], true, 1]
          "none" -> []
        end
      end

      deflua(plain(), do: [])
    end

    test "returns the results when they are as declared" do
      lua = Lua.load_api(Lua.new(), Results)
      assert {[[_, _]], %Lua{}} = Lua.API.check_returns!(lua, "r.get", ["ok"])
      assert {[[], true], _} = Lua.API.check_returns!(lua, ["r", "get"], ["empty"])
    end

    test "says where they differ" do
      lua = Lua.load_api(Lua.new(), Results)

      for {kind, message} <- [
            {"field", "result #1[2].title: string expected, got nil"},
            {"list", "which is not a list"},
            {"many", "2 results declared, got 3"},
            {"none", "result #1: table expected, got nil"}
          ] do
        error = assert_raise RuntimeError, fn -> Lua.API.check_returns!(lua, "r.get", [kind]) end
        assert error.message =~ "r.get: " and error.message =~ message
      end
    end

    test "needs a declaration" do
      lua = Lua.load_api(Lua.new(), Results)
      assert_raise ArgumentError, fn -> Lua.API.check_returns!(lua, "r.plain", []) end
      assert_raise ArgumentError, fn -> Lua.API.check_returns!(lua, "r.missing", []) end
    end
  end
end
