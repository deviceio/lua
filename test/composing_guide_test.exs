defmodule ComposingGuideTest do
  # Every Elixir block of these guides runs, and gives what the guide says it does.
  use ExUnit.Case, async: true

  import ExUnit.CaptureIO
  import Lua, only: [sigil_LUA: 2]

  @guide Path.expand("../guides/composing-lua-programs.md", __DIR__)
  @external_resource @guide

  # "A chunk or program can be kept in a module attribute", as can a filled template.
  @chunk elem(Lua.load_chunk!(Lua.new(), ~LUA"return #{1}"), 0)
  @filled ~LUA"return #{2}"
  @program Lua.Fragment.compile!(~LUA"return #{[3]}")

  test "chunks, programs and filled templates can be module attributes" do
    assert {[1], _} = Lua.eval!(@chunk)
    assert {[2], _} = Lua.eval!(@filled)
    assert {[[{1, 3}]], _} = Lua.eval!(@program)
  end

  @upgrading Path.expand("../guides/upgrading-to-2.0.md", __DIR__)
  @external_resource @upgrading

  # A block may use the names bound by the blocks before it in its section.
  @guides (for path <- [@guide, @upgrading] do
             sections =
               path
               |> File.read!()
               |> String.split(~r/^##+ /m)
               |> Enum.map(fn section ->
                 [title, body] = String.split(section, "\n", parts: 2)
                 blocks = ~r/```elixir\n(.*?)\n```/s |> Regex.scan(body, capture: :all_but_first) |> Enum.map(&hd/1)
                 {String.trim_leading(title, "# "), blocks}
               end)
               |> Enum.reject(fn {_title, blocks} -> blocks == [] end)

             {Path.basename(path), sections}
           end)

  # What a section's text takes as given.
  defp given(lua_snippet) do
    [id: 7, key: "name", value: "Ada", piece: lua_snippet, name: "f"]
  end

  # One test a guide, in its order: a section may call a module that an earlier
  # one defines.
  for {guide, sections} <- @guides do
    test "the examples of #{guide} run, section by section" do
      capture_io(fn ->
        for {title, blocks} <- unquote(Macro.escape(sections)) do
          try do
            Enum.reduce(blocks, given(~LUA|print("piece")|), &run/2)
          rescue
            error -> reraise "under #{inspect(title)}: " <> Exception.message(error), __STACKTRACE__
          end
        end
      end)
    end
  end

  # Runs a block, checking each `#=>` line against the code above it.
  defp run(block, binding) do
    case Regex.split(~r/^#=> (.*)$/m, block, include_captures: true) do
      [code] -> code |> evaluate(binding) |> elem(1)
      parts -> check(parts, binding)
    end
  end

  defp check([code], binding), do: code |> evaluate(binding) |> elem(1)

  defp check([code, "#=> ** (" <> raised | rest], binding) do
    [module, message] = String.split(raised, ") ", parts: 2)
    error = assert_raise Module.concat([module]), fn -> evaluate(code, binding) end
    said = Exception.message(error)

    # The file in the guide is the reader's, so only the words are compared.
    assert said =~ message |> String.split(" (at ") |> hd() |> String.replace_prefix("Lua runtime error: ", "")

    for "#=>     written at " <> rest <- rest, do: assert(said =~ rest |> String.split(", ") |> List.last())

    binding
  end

  defp check([code, "#=> " <> expected | rest], binding) do
    {result, binding} = evaluate(code, binding)
    assert result == expected |> Code.eval_string() |> elem(0), "#{code}\nexpected #{expected}"
    check(rest, binding)
  end

  defp evaluate(code, binding), do: Code.eval_string("import Lua\nimport ExUnit.Assertions\n" <> code, binding)
end
