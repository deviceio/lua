defmodule DemoWeb.ClientInputTest do
  use DemoWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias Website.ClientInput

  @huge String.duplicate("a", 200_000)

  defp assigns(view), do: :sys.get_state(view.pid).socket.assigns

  defp shrinks_below?(pid, limit, tries \\ 500) do
    {:memory, bytes} = Process.info(pid, :memory)

    cond do
      bytes < limit -> true
      tries == 0 -> false
      true -> Process.sleep(10) && shrinks_below?(pid, limit, tries - 1)
    end
  end

  # Counts the collections a traced page still receives, until half a second
  # passes without one. A page that asked for another after each would never go
  # quiet, so the count stops at three.
  defp collections(count \\ 1)
  defp collections(count) when count > 2, do: count

  defp collections(count) do
    receive do
      {:trace, _, :receive, DemoWeb.CollectGarbage} -> collections(count + 1)
    after
      500 -> count
    end
  end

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

  for path <- ["/playground/hello", "/tour"] do
    test "#{path} keeps the too-long message when it stops a run in progress", %{conn: conn} do
      {:ok, view, _html} = live(conn, unquote(path), on_error: :warn)

      render_submit(view, "run", %{"source" => "while true do end"})
      render_submit(view, "run", %{"source" => @huge})

      # Whatever the stopped run still has to say has arrived once this returns.
      assert render_async(view, 5_000) =~ "The source is over 20000 bytes."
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

  @many_statements Enum.map_join(1..1_800, " ", &"x#{rem(&1, 150)}=#{&1}")

  test "a shared link to a long script keeps only part of its listing", %{conn: conn} do
    encoded = Base.url_encode64(:zlib.gzip(@many_statements), padding: false)

    {:ok, view, _html} = live(conn, "/playground?source=" <> encoded, on_error: :warn)
    render_hook(view, "run", %{"source" => @many_statements})
    html = render_async(view)

    assert Enum.sum(Enum.map(assigns(view).blocks, &length(&1.instructions))) == 500
    assert html =~ "more instructions are not shown."
  end

  test "a page does not sit on the garbage its rendering left", %{conn: conn} do
    encoded = Base.url_encode64(:zlib.gzip(@many_statements), padding: false)

    {:ok, view, _html} = live(conn, "/playground?source=" <> encoded, on_error: :warn)

    assert shrinks_below?(view.pid, 2_000_000)
  end

  test "a page at rest is left alone", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/playground/hello", on_error: :warn)
    :erlang.trace(view.pid, true, [:receive])
    render_change(view, "source-changed", %{"source" => "print(1)"})

    # The render above asks for one collection, and the one the mount asked for
    # may still be on its way.
    assert_receive {:trace, _, :receive, DemoWeb.CollectGarbage}
    assert collections() <= 2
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

  describe "a request body" do
    @limit DemoWeb.Plugs.BodyLimit.max_bytes()

    test "over the limit is refused before the long-poll transport reads it", %{conn: conn} do
      conn =
        conn
        |> put_req_header("content-type", "application/x-ndjson")
        |> put_req_header("content-length", Integer.to_string(@limit + 1))
        |> post("/live/longpoll?vsn=2.0.0&token=none", "[]")

      assert conn.status == 413
    end

    test "of undeclared length is refused", %{conn: conn} do
      conn =
        conn
        |> put_req_header("content-type", "application/x-ndjson")
        |> put_req_header("transfer-encoding", "chunked")
        |> post("/live/longpoll?vsn=2.0.0&token=none", "[]")

      assert conn.status == 411
    end

    test "with neither length header, as HTTP/2 allows, is refused", %{conn: conn} do
      conn =
        conn
        |> put_req_header("content-type", "application/x-ndjson")
        |> post("/live/longpoll?vsn=2.0.0&token=none", "[]")

      assert conn.status == 411
    end

    test "within the limit reaches the transport", %{conn: conn} do
      conn =
        conn
        |> put_req_header("content-type", "application/x-ndjson")
        |> put_req_header("content-length", Integer.to_string(@limit))
        |> post("/live/longpoll?vsn=2.0.0&token=none", "[]")

      # The transport's own answer for a session it does not know.
      assert conn.resp_body =~ "410"
    end
  end
end
