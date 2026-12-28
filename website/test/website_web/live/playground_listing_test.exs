defmodule DemoWeb.PlaygroundListingTest do
  @moduledoc """
  The listing a playground page opens with is the listing of the text in its
  editor, so its line numbers are the editor's.
  """

  use DemoWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias Website.LuaSandbox

  defp open(conn, id) do
    {:ok, view, html} = live(conn, "/playground/#{id}", on_error: :warn)

    source =
      html
      |> LazyHTML.from_document()
      |> LazyHTML.query("#lua-source")
      |> LazyHTML.text()

    {view, source}
  end

  for %{id: id} <- LuaSandbox.examples() do
    test "#{id} opens with the listing of its editor text", %{conn: conn} do
      {view, source} = open(conn, unquote(id))

      expected =
        case LuaSandbox.compile(source) do
          {:ok, _chunk, blocks} -> blocks
          {:error, _} -> []
        end

      assert :sys.get_state(view.pid).socket.assigns.blocks == expected
    end
  end

  test "a row of the infinite loop points at its line in the editor", %{conn: conn} do
    {view, source} = open(conn, "timeout")

    line = Enum.find_index(String.split(source, "\n"), &(&1 =~ "n = n + 1")) + 1

    assert has_element?(view, ~s|#bytecode-table-0 [data-line="#{line}"]|, "add")
  end
end
