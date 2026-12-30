defmodule Lua.FilesGuideTest do
  use ExUnit.Case, async: true

  # Runs every Elixir block of the guide, each on its own.
  @guide "guides/files.md"
  @external_resource @guide

  @blocks ~r/^```elixir\n(.*?)^```/ms
          |> Regex.scan(File.read!(@guide), capture: :all_but_first)
          |> List.flatten()

  test "the guide has examples" do
    assert length(@blocks) > 4
  end

  for {block, index} <- Enum.with_index(@blocks, 1) do
    test "example #{index} of the guide runs" do
      Code.eval_string(unquote(block))
    end
  end
end
