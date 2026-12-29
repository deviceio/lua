defmodule Website.StdlibTest do
  use ExUnit.Case, async: true

  alias Website.LuaSandbox
  alias Website.Stdlib
  alias Website.Stdlib.Examples

  defp entries, do: Enum.flat_map(Stdlib.build(), & &1.entries)

  defp entry(name), do: Enum.find(entries(), &(&1.name == name))

  test "lists every entry the docs API returns, once each" do
    documented = for doc <- Lua.docs(Lua.new()), doc.source == :stdlib, do: doc.name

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

  test "links to the Playground only for what it can run" do
    assert "/playground?source=" <> _ = entry("string.rep").playground
    assert entry("os.getenv").playground == nil
    assert entry("coroutine.create").playground == nil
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
