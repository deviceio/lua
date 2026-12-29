defmodule Website.StdlibTest do
  use ExUnit.Case, async: true

  alias Website.LuaSandbox
  alias Website.Stdlib
  alias Website.Stdlib.Examples

  defp entries, do: Enum.flat_map(Stdlib.build(), & &1.entries)

  defp entry(name), do: Enum.find(entries(), &(&1.name == name))

  test "lists every entry the docs API returns, once each" do
    docs = Lua.docs(Lua.new())
    documented = Enum.map(docs, & &1.name)

    # The page keeps only the standard library's, so a state the site builds
    # must have nothing else, or entries would be dropped without a word.
    assert Enum.all?(docs, &(&1.source == :stdlib))
    assert Enum.sort(Enum.map(entries(), & &1.name)) == Enum.sort(documented)
    assert length(Enum.uniq_by(entries(), & &1.id)) == length(documented)
  end

  test "groups by module, with globals first and file methods apart" do
    modules = Stdlib.build()

    assert hd(modules).key == "base"

    assert Enum.all?(
             Enum.find(modules, &(&1.key == "file")).entries,
             &String.starts_with?(&1.name, "file:")
           )

    refute Enum.find(modules, &(&1.key == "coroutine")).available?
  end

  test "marks what a script cannot simply call" do
    assert entry("print").marks == []
    assert entry("os.getenv").marks == [:sandboxed]
    assert entry("io.open").marks == [:sandboxed, :filesystem]
    assert entry("lfs.mkdir").marks == [:filesystem, :differs]
    assert entry("file:read").marks == [:filesystem]
    assert entry("coroutine.create").marks == [:not_available]
    assert entry("os.execute").marks == [:not_available]
    assert :differs in entry("string.format").marks
  end

  test "shows the library's compatibility notes with their entries" do
    for doc <- Lua.docs(Lua.new(sandbox: Lua.Sandbox.files(%{}))), doc.status != :unavailable do
      expected =
        for key <- [:differs, :partial, :limits],
            text = doc.compatibility[key],
            do: {key, text}

      assert entry(doc.name).notes == expected, doc.name
    end
  end

  test "links to the Playground only for what it can run" do
    assert "/playground?source=" <> _ = entry("string.rep").playground
    assert entry("os.getenv").playground == nil
    assert entry("coroutine.create").playground == nil
  end

  test "gives Run to every example but what would read the server's environment" do
    without = for %{example: example, run: nil} = entry <- entries(), example, do: entry.name

    assert Enum.all?(without, &(&1 == "os.getenv"))
    assert entry("string.rep").run == :default
    assert Enum.all?(entries(), &(&1.example || !&1.run))
  end

  test "every example runs green in the state the page runs it in" do
    for %{run: profile, example: source, name: name} <- entries(), profile do
      result = LuaSandbox.run(source, nil, profile: profile, bytecode: false)

      assert result.status == :ok, "the example of #{name} fails: #{result.error}"
      assert printed(result.output) == expected(source, result.output), name
    end
  end

  defp words(line), do: line |> String.split() |> Enum.join(" ")

  defp printed(output), do: output |> String.split("\n", trim: true) |> Enum.map(&words/1)

  # A `-->` comment is a line the example prints. An example without any says
  # nothing of its output, which then only has to be there.
  defp expected(source, output) do
    case for([_, line] <- Regex.scan(~r/-->(.*)$/m, source), do: words(line)) do
      [] -> if output == "", do: ["something"], else: printed(output)
      lines -> lines
    end
  end

  test "every example runs in the Playground's state and uses what it shows" do
    documented = Map.new(Lua.docs(Lua.new()), &{&1.name, &1.status})

    for {name, source} <- Examples.all() do
      assert documented[name] == :available, "#{name} is not something a default state can call"
      assert source =~ name, "the example of #{name} does not use it"

      assert %{status: :ok, output: output} = LuaSandbox.run(source),
             "the example of #{name} fails"

      assert output != "", "the example of #{name} shows nothing"
    end
  end
end
