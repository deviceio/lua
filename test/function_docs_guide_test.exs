defmodule FunctionDocsGuideTest do
  use ExUnit.Case, async: true

  @guide Path.expand("../guides/function-docs.md", __DIR__)
  @external_resource @guide
  # A block ends at a fence in the first column: the `lua` examples in a `@doc`
  # are indented.
  @blocks ~r/^```elixir\n(.*?)\n^```$/ms
          |> Regex.scan(File.read!(@guide), capture: :all_but_first)
          |> Enum.map(&hd/1)

  # The API is a module, so it is defined once for the whole file.
  for api <- ["api", "types"] do
    @blocks
    |> Enum.find(&String.starts_with?(&1, "# #{api}\n"))
    |> Code.eval_string()
  end

  defp run(name) do
    code = Enum.find(@blocks, &String.starts_with?(&1, "# #{name}\n"))
    {_, binding} = Code.eval_string(code)
    Map.new(binding)
  end

  test "every block in the guide has a test here" do
    assert Enum.map(@blocks, &hd(String.split(&1, "\n"))) == [
             "# api",
             "# read",
             "# list",
             "# help",
             "# types",
             "# error",
             "# tool",
             "# check"
           ]
  end

  test "reads the docs" do
    binding = run("read")

    assert binding.signatures == ["docs.count()", "docs.search(query [, limit])"]
    assert binding.search.summary == "Finds pages whose title contains `query`, at most `limit` of them."
    assert binding.search.examples == ["for _, title in ipairs(docs.search(\"install\")) do print(title) end\n"]
  end

  test "lists them" do
    assert run("list").text ==
             "docs.count() -- Counts the pages.\n" <>
               "docs.search(query [, limit]) -- Finds pages whose title contains `query`, at most `limit` of them."
  end

  test "looks them up from Lua" do
    assert run("help").results == [
             "docs.search(query [, limit])",
             "for _, title in ipairs(docs.search(\"install\")) do print(title) end\n"
           ]
  end

  test "rejects an argument of another type" do
    assert run("error").message == ~s|bad argument #2 to 'docs.search' (limit: integer expected, got "5")|
  end

  test "makes a tool schema" do
    assert run("tool").tool == %{
             name: "docs_search",
             description: "Finds pages whose title contains `query`.",
             input_schema: %{
               type: "object",
               properties: %{
                 "query" => %{type: "string"},
                 "limit" => %{type: "integer", description: "How many pages at most."}
               },
               required: ["query"]
             }
           }
  end

  test "checks the results" do
    assert run("check").results == [[{1, "Upgrade"}]]
  end
end
