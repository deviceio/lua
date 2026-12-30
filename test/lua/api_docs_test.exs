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

  # What the host loaded, without the standard library's own entries.
  defp host_docs(lua), do: Enum.filter(Lua.docs(lua), &(&1.source == :host))

  defp signatures(docs), do: Enum.flat_map(docs, &lines/1)
  defp lines(doc), do: Enum.map(doc.signatures, & &1.signature)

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
      assert [%{params: [%{name: "query", optional?: false}, %{name: "limit", optional?: true}]}] = doc.signatures
      assert doc.status == :available
      refute doc.variadic?
    end

    test "a function without @doc is listed with its signature alone" do
      doc = by_name(Lua.API.docs(Pages), "docs.ping")

      assert %Lua.Doc{doc: nil, summary: nil, examples: []} = doc
    end

    test "a variadic function takes ..." do
      assert %Lua.Doc{variadic?: true, signatures: [%{params: []}]} = by_name(Lua.API.docs(Pages), "docs.count")
    end

    test "has one signature for each arity, and the first text" do
      doc = by_name(Lua.API.docs(Shapes), "fetch")

      assert doc.doc == "Fetches by id."

      assert doc.signatures == [
               %{signature: "fetch(id)", params: [%{name: "id", optional?: false}]},
               %{
                 signature: "fetch(name, id)",
                 params: [%{name: "name", optional?: false}, %{name: "id", optional?: false}]
               }
             ]
    end

    test "has one entry for several clauses, named by the clauses that name the argument" do
      doc = by_name(Lua.API.docs(Shapes), "kind")

      assert lines(doc) == ["kind(value)"]
      assert doc.doc == "Says what kind of value it is."
      assert lines(by_name(Lua.API.docs(Shapes), "matched")) == ["matched(table)"]
    end

    test "names arguments written as patterns, or numbers them" do
      assert lines(by_name(Lua.API.docs(Shapes), "patterns")) == ["patterns(opts, arg2, arg3)"]
    end

    test "brackets optional arguments" do
      docs = Lua.API.docs(Shapes)

      assert lines(by_name(docs, "trailing")) == ["trailing(a [, b [, c]])"]
      assert lines(by_name(docs, "leading")) == ["leading([a,] b)"]
      assert lines(by_name(docs, "optional")) == ["optional([a])"]
      assert lines(by_name(docs, "ready?")) == ["ready?()"]
    end

    test "leaves out the arity that @doc false hides" do
      doc = by_name(Lua.API.docs(Shapes), "half")

      assert lines(doc) == ["half(a, b)"]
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

      assert [%{signatures: [%{signature: "fetch(id, table)"}], doc: nil}] = Lua.API.docs(Partly)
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
      assert host_docs(Lua.new()) == []
      assert host_docs(Lua.new(sandboxed: [])) == []
      assert host_docs(Lua.new(exclude: [[:require]])) == []
    end

    test "names functions under the scope they were loaded with" do
      lua = Lua.load_api(Lua.new(), Pages, scope: ["manual"])

      assert signatures(host_docs(lua)) == [
               "manual.count(...)",
               "manual.ping(opts)",
               "manual.search(query [, limit])"
             ]
    end

    test "leaves out a module with docs: false" do
      lua = Lua.new() |> Lua.load_api(Quiet) |> Lua.load_api(Override)

      assert signatures(host_docs(lua)) == ["docs.other()"]
    end

    test "lists a module loaded twice once" do
      lua = Lua.new() |> Lua.load_api(Override) |> Lua.load_api(Override)

      assert signatures(host_docs(lua)) == ["docs.other()"]
    end

    test "drops what a later load of the same scope replaced, as the VM does" do
      lua = Lua.new() |> Lua.load_api(Pages) |> Lua.load_api(Override)

      assert {["nil"], _} = Lua.eval!(lua, "return type(docs.search)")
      assert signatures(host_docs(lua)) == ["docs.other()"]
    end

    test "drops a table of functions which a global function replaced" do
      defmodule Named do
        @moduledoc false
        use Lua.API

        deflua(docs(), do: 1)
      end

      lua = Lua.new() |> Lua.load_api(Pages) |> Lua.load_api(Named)

      assert {["function"], _} = Lua.eval!(lua, "return type(docs)")
      assert signatures(host_docs(lua)) == ["docs()"]
    end

    test "keeps the functions of other global modules" do
      lua = Lua.new() |> Lua.load_api(Shapes) |> Lua.load_api(Pages, scope: [])

      assert by_name(host_docs(lua), "fetch")
      assert by_name(host_docs(lua), "search")
    end

    test "does not list what install/3 or set!/3 sets" do
      lua = Lua.new() |> Lua.load_api(Installs) |> Lua.set!([:mine], fn _ -> [] end)

      assert signatures(host_docs(lua)) == ["installs.main()"]
    end

    test "is kept through an evaluation, and reaches a function called by Lua" do
      defmodule Counts do
        @moduledoc false
        use Lua.API

        deflua(how_many(), state, do: {Enum.count(Lua.docs(state), &(&1.source == :host)), state})
      end

      lua = Lua.new() |> Lua.load_api(Counts) |> Lua.load_api(Pages)
      assert {[4], lua} = Lua.eval!(lua, "return how_many()")
      assert length(host_docs(lua)) == 4
    end
  end

  describe "status" do
    test "is :sandboxed for a path blocked after the load" do
      lua = Lua.new() |> Lua.load_api(Pages) |> Lua.sandbox([:docs, :search])

      assert by_name(host_docs(lua), "docs.search").status == :sandboxed
      assert by_name(host_docs(lua), "docs.ping").status == :available
      assert {[false, _], _} = Lua.eval!(lua, "return pcall(docs.search, 'a')")
    end

    test "is :sandboxed for every function of a blocked scope" do
      lua = Lua.new() |> Lua.load_api(Pages) |> Lua.sandbox(["docs"])

      assert Enum.all?(host_docs(lua), &(&1.status == :sandboxed))
    end

    test "is :available when the function was loaded over the block" do
      lua = Lua.new() |> Lua.sandbox([:docs, :search]) |> Lua.load_api(Pages)

      assert by_name(host_docs(lua), "docs.search").status == :available
      assert {[_], _} = Lua.eval!(lua, "return docs.search('a')")
    end

    test "is not changed by blocking a library function" do
      lua = Lua.new() |> Lua.load_api(Pages) |> Lua.sandbox([:string, :rep])

      assert Enum.all?(host_docs(lua), &(&1.status == :available))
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
      for _, f in ipairs(help.search(...)) do if f.source == "host" then names[#names + 1] = f.name end end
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
      code = ~S|local f = help.search("title contains")[1] return f.signatures[1].signature, f.summary, f.status|

      assert run(lua, code) == [
               "docs.search(query [, limit])",
               "Finds pages whose title contains `query`.",
               "available"
             ]
    end

    test "reads about one function", %{lua: lua} do
      code = """
      local f = help.get("docs.search")
      return f.doc:sub(1, 11), #f.examples, f.signatures[1].params[2].name, f.signatures[1].params[2].optional, f.variadic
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

      assert run(lua, ~S|return manual.get("manual.get").signatures[1].signature|) == ["manual.get(name)"]
    end
  end

  defmodule Huge do
    @moduledoc false
    use Lua.API, scope: "huge"

    @doc String.duplicate("x", 5_000)
    deflua(big(a), do: a)

    @doc "Small.\n\n```lua\n" <> String.duplicate("y = 1\n", 200) <> "```\n"
    deflua(example(), do: 1)
  end

  defmodule Loader do
    @moduledoc false
    use Lua.API

    deflua(enable(), state, do: {[], Lua.load_api(state, Pages)})
  end

  describe "what help costs" do
    defp loaded(modules, opts), do: Enum.reduce(modules, Lua.new(opts), &Lua.load_api(&2, &1))

    test "a loop of searches stops at the instruction budget" do
      for body <- ["help.search('')", "help.search('text')", "help.get('huge.big')", "pcall(help.search, '')"] do
        lua = loaded([Huge, Help], max_instructions: 10_000)
        code = "local n = 0 while true do #{body} n = n + 1 end"

        assert {:error, error, _} = Lua.eval(lua, code)
        assert Exception.message(error) =~ "instruction budget"
      end
    end

    test "a call is charged for what it reads and returns" do
      budget = fn modules, code ->
        match?({:ok, _, _}, Lua.eval(loaded(modules, max_instructions: 300), code))
      end

      # 5,000 bytes are 312 instructions.
      refute budget.([Huge, Help], "return help.get('huge.big')")
      refute budget.([Huge, Help], "return help.search('nothing like it')")
      assert budget.([Huge, Help], "return help.get('huge.nothing')")
      assert budget.([Help], "return help.get('help.get')")
    end

    test "what pcall catches is still paid for" do
      lua = loaded([Huge, Help], max_instructions: 100_000, max_string_bytes: 1_024)
      code = "while true do pcall(help.get, 'huge.big') end"

      assert {:error, error, _} = Lua.eval(lua, code)
      assert Exception.message(error) =~ "instruction budget"
    end

    test "a doc longer than max_string_bytes is not returned" do
      lua = loaded([Huge, Help], max_string_bytes: 1_024)

      for name <- ["huge.big", "huge.example"] do
        assert {[false, message], _} = Lua.eval!(lua, "return pcall(help.get, '#{name}')")
        assert message =~ "resulting string too large"
      end

      # A summary is a string as well.
      assert {[false], _} = Lua.eval!(lua, "return (pcall(help.search, 'huge'))")
      assert {[_], _} = Lua.eval!(lua, "return help.search('huge.example')")
    end

    test "more matches than max_table_elements are not returned" do
      lua = loaded([Huge, Help], max_table_elements: 3)

      assert {[false, message], _} = Lua.eval!(lua, "return pcall(help.search, '')")
      assert message =~ "too many results"
      # The two of the module, and math.huge.
      assert {[3], _} = Lua.eval!(lua, "return #help.search('huge')")
    end
  end

  describe "after a failed pcall" do
    setup do
      %{lua: Lua.new() |> Lua.load_api(Loader) |> Lua.load_api(Help)}
    end

    test "lists an API loaded inside it", %{lua: lua} do
      code = """
      pcall(function() enable(); error("x") end)
      return docs.search("install")[1], help.get("docs.search").status
      """

      assert {["install", "available"], lua} = Lua.eval!(lua, code)
      assert "docs.search" in Enum.map(host_docs(lua), & &1.name)
    end

    test "lists a function blocked and loaded again inside it", %{lua: lua} do
      lua = lua |> Lua.load_api(Pages) |> Lua.sandbox([:docs, :search])

      assert {["available"], _} =
               Lua.eval!(lua, ~S|pcall(function() enable(); error("x") end) return help.get("docs.search").status|)
    end

    test "lists as blocked what was blocked inside it", %{lua: lua} do
      lua =
        lua
        |> Lua.load_api(Pages)
        |> Lua.set!([:block], fn _, lua -> {[], Lua.sandbox(lua, [:docs, :search])} end)

      assert {["sandboxed"], _} =
               Lua.eval!(lua, ~S|pcall(function() block(); error("x") end) return help.get("docs.search").status|)
    end
  end

  describe "what a script can call" do
    setup do
      %{lua: Lua.new() |> Lua.load_api(Pages) |> Lua.load_api(Help)}
    end

    defp names(lua), do: Enum.map(host_docs(lua), & &1.name)

    test "leaves out what set!/3 removed or replaced", %{lua: lua} do
      for changed <- [
            Lua.set!(lua, [:docs, :search], nil),
            Lua.set!(lua, [:docs, :search], fn _ -> [] end),
            Lua.set!(lua, [:docs, :search], "text")
          ] do
        refute "docs.search" in names(changed)
        assert "docs.ping" in names(changed)
        assert {[nil], _} = Lua.eval!(changed, ~S|return help.get("docs.search")|)
        assert {[0], _} = Lua.eval!(changed, ~S|return #help.search("title contains")|)
      end

      assert names(Lua.set!(lua, [:docs], %{})) == ["help.get", "help.search"]
    end

    test "leaves out what the script replaced, and finds what it put back", %{lua: lua} do
      assert {[nil], lua} = Lua.eval!(lua, ~S|kept = docs.search docs.search = nil return help.get("docs.search")|)
      refute "docs.search" in names(lua)

      assert {["available"], _} = Lua.eval!(lua, ~S|docs.search = kept return help.get("docs.search").status|)
    end

    test "leaves out a blocked function which was then replaced", %{lua: lua} do
      lua = lua |> Lua.sandbox([:docs, :search]) |> Lua.set!([:docs, :search], fn _ -> [] end)

      refute "docs.search" in names(lua)
    end

    test "leaves out what was gone before its scope was blocked", %{lua: lua} do
      lua = lua |> Lua.set!([:docs, :search], nil) |> Lua.sandbox([:docs])

      assert names(lua) == ["docs.count", "docs.ping", "help.get", "help.search"]
      assert Enum.map(host_docs(lua), & &1.status) == [:sandboxed, :sandboxed, :available, :available]
    end

    test "keeps an earlier block through a block of the whole scope", %{lua: lua} do
      lua = Lua.sandbox(lua, [:docs, :search])
      {_, lua} = Lua.eval!(lua, "kept = docs")
      lua = Lua.sandbox(lua, [:docs])

      assert {["sandboxed"], lua} = Lua.eval!(lua, ~S|return help.get("docs.search").status|)

      assert {["sandboxed", "available"], _} =
               Lua.eval!(lua, ~S|docs = kept return help.get("docs.search").status, help.get("docs.ping").status|)
    end

    test "tells a script only the name and status of a blocked function", %{lua: lua} do
      lua = Lua.sandbox(lua, [:docs, :search])

      code = """
      local f = help.get("docs.search")
      local keys = {}
      for key in pairs(f) do keys[#keys + 1] = key end
      table.sort(keys)
      return table.concat(keys, " "), f.status, #help.search("title contains"), help.search("docs.search")[1].summary
      """

      assert {["name source status", "sandboxed", 0, nil], _} = Lua.eval!(lua, code)
      assert %{doc: "Finds pages" <> _} = Enum.find(host_docs(lua), &(&1.name == "docs.search"))
    end
  end

  describe "the text" do
    defmodule Fences do
      @moduledoc false
      use Lua.API

      @doc """
      A summary over
      two lines.

      ```Lua
      one()
      ```

      ``` lua title="two"
      two()
      ```

      ~~~lua
      three()
      ~~~

      ````lua
      four()
      ````

      ````markdown
      ```lua
      not_one()
      ```
      ````

      ```luau
      nor_this()
      ```
      """
      deflua(fenced(), do: 1)
    end

    test "has a summary on one line" do
      assert [%{summary: "A summary over two lines."}] = Lua.API.docs(Fences)
    end

    test "gives the lua blocks however the fence is written" do
      assert [%{examples: ["one()\n", "two()\n", "three()\n", "four()\n"]}] = Lua.API.docs(Fences)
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

      assert [%{signatures: [%{signature: "survive(value)"}], doc: "Survives."}] = Lua.API.docs(module)

      lua = Lua.load_api(Lua.new(), module)
      :code.purge(module)
      :code.delete(module)
      true = Code.prepend_path(dir)

      assert [%{name: "survive"}] = host_docs(lua)
      Code.delete_path(dir)

      :code.purge(module)
      :code.delete(module)
    end
  end
end
