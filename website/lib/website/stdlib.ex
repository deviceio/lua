defmodule Website.Stdlib do
  @moduledoc """
  The standard library as `Lua.docs/1` describes it, arranged for the reference
  page at `/reference/stdlib`.

  Two states the site builds itself are asked: a default one, and one with an
  empty file system. What is listed, its text and its marks all come from the
  library, so a new function shows up without a change here. `build/0` is meant
  to be called once, when the page is compiled.
  """

  alias Website.SharedSource

  # The order modules are shown in. One that is not named here comes last.
  @order ~w(base string table math utf8 os io file lfs package debug coroutine)

  @titles %{"base" => "Basic functions", "file" => "File methods"}

  @doc "The modules in page order, each with its entries sorted by name."
  def build do
    with_files =
      [sandbox: Lua.Sandbox.files(%{})]
      |> Lua.new()
      |> Lua.docs()
      |> Map.new(&{&1.name, &1.status})

    Lua.new()
    |> Lua.docs()
    |> Enum.filter(&(&1.source == :stdlib))
    |> Enum.map(&entry(&1, Map.get(with_files, &1.name, :unavailable)))
    |> Enum.group_by(& &1.module)
    |> Enum.sort_by(fn {module, _entries} ->
      {Enum.find_index(@order, &(&1 == module)) || length(@order), module}
    end)
    |> Enum.map(fn {module, entries} ->
      %{
        key: module,
        id: "module-" <> module,
        title: Map.get(@titles, module, module),
        entries: entries,
        available?: Enum.any?(entries, &(:not_available not in &1.marks))
      }
    end)
  end

  @doc "What each mark says on the page."
  def mark_label(:not_available), do: "Not available"
  def mark_label(:sandboxed), do: "Blocked by default sandbox"
  def mark_label(:filesystem), do: "Needs a file system"
  def mark_label(:differs), do: "Differs from Lua 5.3"
  def mark_label(:partial), do: "Partial"

  defp entry(doc, status_with_files) do
    marks = marks(doc, status_with_files)
    example = List.first(doc.examples)
    notes = notes(doc.compatibility, marks)

    %{
      name: doc.name,
      module: module(doc.name),
      id: "fn-" <> String.replace(doc.name, ":", "-"),
      signatures: Enum.map(doc.signatures, & &1.signature),
      paragraphs: String.split(doc.doc, "\n\n", trim: true),
      marks: marks,
      notes: notes,
      search:
        String.downcase(
          Enum.join(
            [doc.name, doc.summary] ++ Enum.map(marks, &mark_label/1) ++ Keyword.values(notes),
            " "
          )
        ),
      example: example,
      run: example && profile(doc),
      playground: playground(doc, example)
    }
  end

  # Which of `Website.LuaSandbox`'s states an entry's example runs in, or nil
  # where running it, or an edit of it, would read something of this server.
  defp profile(%{name: "os.getenv"}), do: nil
  defp profile(%{compatibility: %{filesystem: _}}), do: :files
  # Writes to the file system without being marked as needing one.
  defp profile(%{name: "os.tmpname"}), do: :files
  defp profile(%{name: name}) when name in ["load", "dofile", "loadfile"], do: :load
  defp profile(%{name: "debug." <> _}), do: :debug
  defp profile(%{name: name}) when name in ["require", "package"], do: :require
  defp profile(%{name: "package." <> _}), do: :require
  defp profile(_doc), do: :default

  # The library's own sentences about an entry, which its description leaves
  # out. What neither state has needs none.
  defp notes(_compatibility, [:not_available]), do: []

  defp notes(compatibility, _marks) do
    for key <- [:differs, :partial, :limits], text = compatibility[key], do: {key, text}
  end

  @doc "What introduces a note on the page."
  def note_label(:differs), do: "Differs from Lua 5.3"
  def note_label(:partial), do: "Partial"
  def note_label(:limits), do: "Bounded by"

  defp module("file:" <> _), do: "file"

  defp module(name) do
    case String.split(name, ".", parts: 2) do
      [module, _] -> module
      [_] -> "base"
    end
  end

  # An entry that neither state can call is not there at all. Saying that it is
  # also blocked, or differs, would only mislead.
  defp marks(%{status: :unavailable}, :unavailable), do: [:not_available]

  defp marks(doc, _status_with_files) do
    Enum.filter(
      [
        sandboxed: doc.status == :sandboxed,
        filesystem: Map.has_key?(doc.compatibility, :filesystem),
        differs: Map.has_key?(doc.compatibility, :differs),
        partial: Map.has_key?(doc.compatibility, :partial)
      ],
      &elem(&1, 1)
    )
    |> Keyword.keys()
  end

  # The Playground runs a default state, so only what that state can call gets a link.
  defp playground(%{status: :available}, example) when is_binary(example),
    do: "/playground?source=" <> SharedSource.encode(example)

  defp playground(_doc, _example), do: nil
end
