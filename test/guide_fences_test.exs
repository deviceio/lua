defmodule GuideFencesTest do
  @moduledoc """
  A code block which holds a fence as long as its own ends there on the docs
  site, and the headings and tables after it show as raw text.
  `mix docs --warnings-as-errors` does not notice, so the pages are read here.
  """
  use ExUnit.Case, async: true

  @root Path.expand("..", __DIR__)

  @pages Enum.map(Mix.Project.config()[:docs][:extras], fn
           {path, _options} -> to_string(path)
           path -> path
         end)

  for page <- @pages do
    test "the code blocks of #{page} open and close where they should" do
      assert broken_fences(File.read!(Path.join(@root, unquote(page)))) == []
    end
  end

  test "finds a fence nested in one of the same length" do
    page = """
    ```elixir
    @doc \"\"\"
      ```lua
      f()
      ```
    \"\"\"
    ```
    """

    assert [{3, "  ```lua"}, {5, "  ```"} | _] = broken_fences(page)
    assert broken_fences(String.replace(page, ~r/^```/m, "````")) == []
  end

  # `{line number, line}` for each fence which is inside a block and as long as
  # the one which opened it, without being its closing line: the same indent
  # and nothing after it. A block left open is `{line number, "not closed"}`.
  defp broken_fences(page) do
    {open, broken} =
      page
      |> String.split("\n")
      |> Enum.with_index(1)
      |> Enum.reduce({nil, []}, fn {line, number}, {open, broken} ->
        case {open, Regex.run(~r/^(\s*)(`{3,}|~{3,})(.*)$/, line, capture: :all_but_first)} do
          {_, nil} ->
            {open, broken}

          {nil, [indent, fence, _info]} ->
            {{indent, fence, number}, broken}

          {{indent, opener, _}, [indent, fence, ""]} ->
            if String.starts_with?(fence, opener), do: {nil, broken}, else: {open, broken}

          {{_, opener, _}, [_, fence, _]} ->
            if String.starts_with?(fence, opener),
              do: {open, [{number, line} | broken]},
              else: {open, broken}
        end
      end)

    case open do
      nil -> Enum.reverse(broken)
      {_, _, number} -> Enum.reverse([{number, "not closed"} | broken])
    end
  end
end
