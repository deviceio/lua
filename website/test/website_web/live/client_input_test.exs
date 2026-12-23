defmodule DemoWeb.ClientInputTest do
  use DemoWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias Website.ClientInput

  @huge String.duplicate("a", 200_000)

  defp assigns(view), do: :sys.get_state(view.pid).socket.assigns

  for path <- ["/playground/hello", "/tour"] do
    test "#{path} keeps only the start of a long script", %{conn: conn} do
      {:ok, view, _html} = live(conn, unquote(path), on_error: :warn)

      render_change(view, "source-changed", %{"source" => @huge})

      assert byte_size(assigns(view).source) == 20_000
      assert :binary.referenced_byte_size(assigns(view).source) == 20_000
    end

    test "#{path} says a long script is too long instead of running a part of it", %{conn: conn} do
      {:ok, view, _html} = live(conn, unquote(path), on_error: :warn)

      html = render_submit(view, "run", %{"source" => "print(1) --" <> @huge})

      assert html =~ "The source is over 20000 bytes."
      assert byte_size(assigns(view).source) == 20_000
      refute assigns(view).running
    end
  end

  test "an unknown example id is not kept", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/playground/hello", on_error: :warn)

    render_click(view, "load-example", %{"id" => @huge})

    assert assigns(view).active_example == "hello"
  end

  test "an unknown example in the address is named only in part", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/playground/hello", on_error: :warn)

    render_patch(view, "/playground?example=" <> @huge)

    assert byte_size(assigns(view).flash["error"]) < 100
  end

  test "the opcode filter keeps only a short query", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/reference/opcodes", on_error: :warn)

    render_change(view, "filter", %{"q" => @huge})

    assert byte_size(assigns(view).query) == 100
  end

  test "a cut ends on a whole character, and a value that is not text is dropped" do
    assert ClientInput.text("aé", 2) == "a"
    assert ClientInput.text(%{"a" => "b"}, 10) == ""
  end

  test "the socket refuses a message larger than any editor sends" do
    websocket = DemoWeb.Endpoint.config(:http)[:websocket_options]

    assert websocket[:max_frame_size] == 262_144
    assert websocket[:max_fragmented_message_size] == 262_144
  end
end
