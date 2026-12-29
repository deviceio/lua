defmodule Lua.ApiDocsTest do
  use ExUnit.Case, async: true

  alias Lua.API.Help

  doctest Lua.API, only: [docs: 2]
  doctest Help

  defmodule Pages do
    @moduledoc false
    use Lua.API, scope: "docs"

    @doc """
    Finds pages whose title contains `query`.

    At most `limit` pages.

    ```lua
    return #docs.search("install")
    --> 1
    ```

        an indented block is not an example

    ```elixir
    nor_is_this()
    ```

    - in a list:

      ```lua
      return 1
        + 1
      ```
    """
    deflua search(query, limit \\ 10) when is_binary(query) do
      [Enum.take(Enum.filter(["install"], &String.contains?(&1, query)), limit)]
    end

    @variadic true
    deflua(count(args), do: length(args))

    deflua(ping(_opts), state, do: {"pong", state})

    @doc false
    deflua(secret(), do: 1)
  end

  defmodule Shapes do
    @moduledoc false
    use Lua.API

    @doc "Fetches by id."
    deflua(fetch(id), do: id)

    @doc "Fetches by name and id."
    deflua(fetch(name, id), do: [name, id])

    @doc "Says what kind of value it is."
    deflua(kind(value) when is_table(value), do: "table")
    deflua(kind(1), do: "one")
    deflua(kind(_other), do: "other")

    deflua(patterns(%{} = opts, {:tref, _}, "x" = _), do: [opts])

    deflua(matched({:tref, _}), state, do: {1, state})
    deflua(matched(table), state, do: {table, state})

    deflua(trailing(a, b \\ 1, c \\ 2), do: [a, b, c])
    deflua(leading(a \\ 1, b), do: [a, b])
    deflua(optional(a \\ 1), do: a)

    deflua(ready?, do: true)

    @doc false
    deflua(half(a), do: a)

    @doc "The shown arity."
    deflua(half(a, b), do: [a, b])

    @doc since: "1.0.0"
    deflua(with_metadata(), do: 1)
  end

  defmodule Quiet do
    @moduledoc false
    use Lua.API, scope: "quiet", docs: false

    @doc "Not kept."
    deflua(hush(), do: nil)
  end

  defmodule Override do
    @moduledoc false
    use Lua.API, scope: "docs"

    deflua(other(), do: 1)
  end

  defmodule Installs do
    @moduledoc false
    use Lua.API, scope: "installs"

    @impl Lua.API
    def install(lua, _scope, _data), do: Lua.set!(lua, [:installs, :extra], fn _ -> [1] end)

    deflua(main(), do: 1)
  end

  defp signatures(docs), do: Enum.map(docs, & &1.signature)

  defp by_name(docs, name), do: Enum.find(docs, &(&1.name == name))

  describe "Lua.API.docs/2" do
    test "reads the functions of a module, sorted by name, without the hidden ones" do
      assert signatures(Lua.API.docs(Pages)) == [
               "docs.count(...)",
               "docs.ping(opts)",
               "docs.search(query [, limit])"
             ]
    end

    test "gives the text, its first paragraph and the lua blocks" do
      doc = by_name(Lua.API.docs(Pages), "docs.search")

      assert doc.summary == "Finds pages whose title contains `query`."
      assert doc.doc =~ "At most `limit` pages."
      assert doc.examples == ["return #docs.search(\"install\")\n--> 1\n", "return 1\n  + 1\n"]
      assert doc.params == [%{name: "query", optional?: false}, %{name: "limit", optional?: true}]
      assert doc.status == :available
      refute doc.variadic?
    end

    test "a function without @doc is listed with its signature alone" do
      doc = by_name(Lua.API.docs(Pages), "docs.ping")

      assert %Lua.Doc{doc: nil, summary: nil, examples: []} = doc
    end

    test "a variadic function takes ..." do
      assert %Lua.Doc{variadic?: true, params: []} = by_name(Lua.API.docs(Pages), "docs.count")
    end

    test "has one signature for each arity, and the first text" do
      doc = by_name(Lua.API.docs(Shapes), "fetch")

      assert doc.signature == "fetch(id)\nfetch(name, id)"
      assert doc.doc == "Fetches by id."
      assert doc.params == [%{name: "name", optional?: false}, %{name: "id", optional?: true}]
    end

    test "has one entry for several clauses, named by the clauses that name the argument" do
      doc = by_name(Lua.API.docs(Shapes), "kind")

      assert doc.signature == "kind(value)"
      assert doc.doc == "Says what kind of value it is."
      assert by_name(Lua.API.docs(Shapes), "matched").signature == "matched(table)"
    end

    test "names arguments written as patterns, or numbers them" do
      assert by_name(Lua.API.docs(Shapes), "patterns").signature == "patterns(opts, arg2, arg3)"
    end

    test "brackets optional arguments" do
      docs = Lua.API.docs(Shapes)

      assert by_name(docs, "trailing").signature == "trailing(a [, b [, c]])"
      assert by_name(docs, "leading").signature == "leading([a,] b)"
      assert by_name(docs, "optional").signature == "optional([a])"
      assert by_name(docs, "ready?").signature == "ready?()"
    end

    test "leaves out the arity that @doc false hides" do
      doc = by_name(Lua.API.docs(Shapes), "half")

      assert doc.signature == "half(a, b)"
      assert doc.doc == "The shown arity."
    end

    test "takes @doc with metadata only as no text" do
      docs = Lua.API.docs(Shapes)

      assert by_name(docs, "with_metadata").doc == nil
    end

    test "numbers an argument written as a pattern only" do
      defmodule Pairs do
        @moduledoc false
        use Lua.API

        deflua(pair({:tref, _}, value), do: value)
      end

      assert signatures(Lua.API.docs(Pairs)) == ["pair(arg1, value)"]
    end

    test "never takes the text of a hidden arity for a visible one" do
      defmodule Partly do
        @moduledoc false
        use Lua.API

        @doc "Only for the host."
        deflua(fetch(id) when is_integer(id), do: id)
        @doc false
        deflua(fetch(id), do: id)

        deflua(fetch(id, table), do: [id, table])
      end

      assert [%{signature: "fetch(id, table)", doc: nil}] = Lua.API.docs(Partly)
    end

    test "names them under the given scope" do
      assert [_, _, %{name: "a.b.search"}] = Lua.API.docs(Pages, scope: ["a", "b"])
      assert [%{name: "count"}, _, _] = Lua.API.docs(Pages, scope: [])
    end

    test "is empty for docs: false and for a module which is no Lua.API" do
      assert Lua.API.docs(Quiet) == []
      assert Lua.API.docs(Enum) == []
    end

    test "raises for a module that is not there" do
      assert_raise ArgumentError, fn -> Lua.API.docs(Lua.NoSuchModule) end
    end
  end

  describe "Lua.docs/1" do
    test "is empty for a new state" do
      assert Lua.docs(Lua.new()) == []
      assert Lua.docs(Lua.new(sandboxed: [])) == []
      assert Lua.docs(Lua.new(exclude: [[:require]])) == []
    end

    test "names functions under the scope they were loaded with" do
      lua = Lua.load_api(Lua.new(), Pages, scope: ["manual"])

      assert signatures(Lua.docs(lua)) == [
               "manual.count(...)",
               "manual.ping(opts)",
               "manual.search(query [, limit])"
             ]
    end

    test "leaves out a module with docs: false" do
      lua = Lua.new() |> Lua.load_api(Quiet) |> Lua.load_api(Override)

      assert signatures(Lua.docs(lua)) == ["docs.other()"]
    end

    test "lists a module loaded twice once" do
      lua = Lua.new() |> Lua.load_api(Override) |> Lua.load_api(Override)

      assert signatures(Lua.docs(lua)) == ["docs.other()"]
    end

    test "drops what a later load of the same scope replaced, as the VM does" do
      lua = Lua.new() |> Lua.load_api(Pages) |> Lua.load_api(Override)

      assert {["nil"], _} = Lua.eval!(lua, "return type(docs.search)")
      assert signatures(Lua.docs(lua)) == ["docs.other()"]
    end

    test "drops a table of functions which a global function replaced" do
      defmodule Named do
        @moduledoc false
        use Lua.API

        deflua(docs(), do: 1)
      end

      lua = Lua.new() |> Lua.load_api(Pages) |> Lua.load_api(Named)

      assert {["function"], _} = Lua.eval!(lua, "return type(docs)")
      assert signatures(Lua.docs(lua)) == ["docs()"]
    end

    test "keeps the functions of other global modules" do
      lua = Lua.new() |> Lua.load_api(Shapes) |> Lua.load_api(Pages, scope: [])

      assert by_name(Lua.docs(lua), "fetch")
      assert by_name(Lua.docs(lua), "search")
    end

    test "does not list what install/3 or set!/3 sets" do
      lua = Lua.new() |> Lua.load_api(Installs) |> Lua.set!([:mine], fn _ -> [] end)

      assert signatures(Lua.docs(lua)) == ["installs.main()"]
    end

    test "is kept through an evaluation, and reaches a function called by Lua" do
      defmodule Counts do
        @moduledoc false
        use Lua.API

        deflua(how_many(), state, do: {length(Lua.docs(state)), state})
      end

      lua = Lua.new() |> Lua.load_api(Counts) |> Lua.load_api(Pages)
      assert {[4], lua} = Lua.eval!(lua, "return how_many()")
      assert length(Lua.docs(lua)) == 4
    end
  end

  describe "status" do
    test "is :sandboxed for a path blocked after the load" do
      lua = Lua.new() |> Lua.load_api(Pages) |> Lua.sandbox([:docs, :search])

      assert by_name(Lua.docs(lua), "docs.search").status == :sandboxed
      assert by_name(Lua.docs(lua), "docs.ping").status == :available
      assert {[false, _], _} = Lua.eval!(lua, "return pcall(docs.search, 'a')")
    end

    test "is :sandboxed for every function of a blocked scope" do
      lua = Lua.new() |> Lua.load_api(Pages) |> Lua.sandbox(["docs"])

      assert Enum.all?(Lua.docs(lua), &(&1.status == :sandboxed))
    end

    test "is :available when the function was loaded over the block" do
      lua = Lua.new() |> Lua.sandbox([:docs, :search]) |> Lua.load_api(Pages)

      assert by_name(Lua.docs(lua), "docs.search").status == :available
      assert {[_], _} = Lua.eval!(lua, "return docs.search('a')")
    end

    test "is not changed by blocking a library function" do
      lua = Lua.new() |> Lua.load_api(Pages) |> Lua.sandbox([:string, :rep])

      assert Enum.all?(Lua.docs(lua), &(&1.status == :available))
    end
  end

  describe "Lua.API.Help" do
    setup do
      %{lua: Lua.new() |> Lua.load_api(Pages) |> Lua.load_api(Help)}
    end

    defp run(lua, code), do: elem(Lua.eval!(lua, code), 0)

    test "is not there unless loaded" do
      assert run(Lua.new(), "return type(help)") == ["nil"]
    end

    test "searches names and text, ignoring case", %{lua: lua} do
      code = """
      local names = {}
      for _, f in ipairs(help.search(...)) do names[#names + 1] = f.name end
      return table.concat(names, " ")
      """

      search = fn query -> run(lua, "return (function(...) #{code} end)(#{query})") end

      assert search.(~s|"TITLE contains"|) == ["docs.search"]
      assert search.(~s|"docs."|) == ["docs.count docs.ping docs.search"]
      assert search.("") == ["docs.count docs.ping docs.search help.get help.search"]
      assert search.(~s|"d.cs"|) == [""]
      assert search.(~s|"secret"|) == [""]
    end

    test "gives the signature, summary and status of each result", %{lua: lua} do
      code = ~S|local f = help.search("title contains")[1] return f.signature, f.summary, f.status|

      assert run(lua, code) == [
               "docs.search(query [, limit])",
               "Finds pages whose title contains `query`.",
               "available"
             ]
    end

    test "reads about one function", %{lua: lua} do
      code = """
      local f = help.get("docs.search")
      return f.doc:sub(1, 11), #f.examples, f.params[2].name, f.params[2].optional, f.variadic
      """

      assert run(lua, code) == ["Finds pages", 2, "limit", true, false]
      assert run(lua, ~S|return help.get("docs.ping").doc|) == [nil]
      assert run(lua, ~S|return help.get("docs.secret")|) == [nil]
      assert run(lua, ~S|return help.get(1)|) == [nil]
    end

    test "marks a sandboxed function", %{lua: lua} do
      lua = Lua.sandbox(lua, [:docs, :ping])

      assert run(lua, ~S|return help.get("docs.ping").status|) == ["sandboxed"]
    end

    test "refuses a query which is no string, or a long one", %{lua: lua} do
      for query <- ["5", ~S|string.rep("a", 201)|] do
        assert [false, message] = run(lua, "return pcall(help.search, #{query})")
        assert message =~ "help.search() failed, query must be a string of at most 200 bytes"
      end

      assert [_] = run(lua, ~S|return help.search(string.rep("a", 200))|)
    end

    test "takes another scope" do
      lua = Lua.load_api(Lua.new(), Help, scope: ["manual"])

      assert run(lua, ~S|return manual.get("manual.get").signature|) == ["manual.get(name)"]
    end
  end

  describe "a module built without its BEAM docs chunk" do
    @describetag :tmp_dir

    test "keeps its docs when the beam file is stripped, as in a release", %{tmp_dir: dir} do
      [{module, beam}] =
        Code.compile_string("""
        defmodule Lua.ApiDocsTest.Stripped do
          @moduledoc false
          use Lua.API

          @doc "Survives."
          deflua survive(value), do: value
        end
        """)

      {:ok, {^module, stripped}} = :beam_lib.strip(beam)
      path = Path.join(dir, "#{module}.beam")
      File.write!(path, stripped)

      :code.purge(module)
      :code.delete(module)
      {:module, ^module} = :code.load_abs(String.to_charlist(Path.rootname(path)))

      assert [%{signature: "survive(value)", doc: "Survives."}] = Lua.API.docs(module)

      :code.purge(module)
      :code.delete(module)
    end
  end
end
