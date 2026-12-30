defmodule FunctionDocsGuideTest do
  use ExUnit.Case, async: true

  @guide Path.expand("../guides/function-docs.md", __DIR__)
  @external_resource @guide
  # A block ends at a fence in the first column as long as the one which opened
  # it: the `lua` examples in a `@doc` are indented. A block which holds such a
  # fence is opened with four backticks.
  @blocks ~r/^(`{3,4})elixir\n(.*?)\n^\1$/ms
          |> Regex.scan(File.read!(@guide), capture: :all_but_first)
          |> Enum.map(fn [_fence, code] -> code end)

  # The API is a module, so it is defined once for the whole file.
  @blocks
  |> Enum.find(&String.starts_with?(&1, "# api\n"))
  |> Code.eval_string()

  defp run(name) do
    code = Enum.find(@blocks, &String.starts_with?(&1, "# #{name}\n"))
    {_, binding} = Code.eval_string(code)
    Map.new(binding)
  end

  test "every block in the guide has a test here" do
    assert Enum.map(@blocks, &hd(String.split(&1, "\n"))) == ["# api", "# read", "# list", "# help", "# stdlib"]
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

  test "looks up the standard library" do
    assert run("stdlib").results == [
             "string.format(formatstring, ...)",
             "available",
             "unavailable",
             ~s{print(string.rep("ab", 3, ",")) --> ab,ab,ab\n}
           ]
  end

  test "looks them up from Lua" do
    assert run("help").results == [
             "docs.search(query [, limit])",
             "for _, title in ipairs(docs.search(\"install\")) do print(title) end\n"
           ]
  end
end
