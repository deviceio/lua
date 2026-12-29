defmodule DemoWeb.CompileOutsideRunTest do
  @moduledoc """
  A page never parses a visitor's script itself. Only a run does, which is what
  has a turn, a memory limit and a time limit.
  """

  # Traces the parser in every process.
  use DemoWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  @marker "visitor_made_this"
  @source "local #{@marker} = 1 return #{@marker}"

  setup do
    {:module, _} = Code.ensure_loaded(Lua.Parser)
    :erlang.trace_pattern({Lua.Parser, :parse_structured, :_}, true, [:global])
    :erlang.trace(:all, true, [:call])

    on_exit(fn ->
      :erlang.trace_pattern({Lua.Parser, :parse_structured, :_}, false, [:global])
    end)
  end

  # The processes that have parsed the visitor's script since the last call.
  defp parsers do
    ref = :erlang.trace_delivered(:all)
    assert_receive {:trace_delivered, :all, ^ref}
    drain([])
  end

  defp drain(pids) do
    receive do
      {:trace, pid, :call, {Lua.Parser, :parse_structured, [source | _]}} ->
        drain(if source =~ @marker, do: [pid | pids], else: pids)
    after
      0 -> Enum.reverse(pids)
    end
  end

  defp link(source), do: source |> :zlib.gzip() |> Base.url_encode64(padding: false)

  defp blocks(view), do: :sys.get_state(view.pid).socket.assigns.blocks

  test "a shared link compiles nothing until Run", %{conn: conn} do
    {:ok, view, html} =
      live(conn, "/playground?source=" <> link(@source), on_error: :warn)

    assert parsers() == []
    assert blocks(view) == []
    assert html =~ "Bytecode appears here after a successful run."

    render_hook(view, "run", %{"source" => @source})
    render_async(view)

    assert [runner] = parsers()
    assert runner != view.pid
    assert [_ | _] = blocks(view)
  end

  test "the Tour's panel does not compile what is typed", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/tour/values", on_error: :warn)
    render_click(view, "toggle-bytecode")
    lesson_listing = view |> element("#bytecode-table-0") |> render()

    render_change(view, "source-changed", %{"source" => @source})

    assert parsers() == []
    assert view |> element("#bytecode-table-0") |> render() == lesson_listing

    render_hook(view, "run", %{"source" => @source})
    render_async(view)

    assert [runner] = parsers()
    assert runner != view.pid
    refute view |> element("#bytecode-table-0") |> render() == lesson_listing

    # A later edit leaves the last run's listing where it is.
    run_listing = view |> element("#bytecode-table-0") |> render()
    render_change(view, "source-changed", %{"source" => @source <> " -- more"})

    assert parsers() == []
    assert view |> element("#bytecode-table-0") |> render() == run_listing
  end

  test "a run that does not finish leaves the Tour's panel empty", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/tour/values", on_error: :warn)
    render_click(view, "toggle-bytecode")

    render_hook(view, "run", %{"source" => "#{@marker} = = 1"})
    html = render_async(view)

    assert html =~ "No bytecode: the last run did not finish."
    refute has_element?(view, "#bytecode-table-0")
  end

  test "a source value over the size cap is turned away", %{conn: conn} do
    over = String.duplicate("A", Website.SharedSource.max_encoded_bytes() + 1)

    assert {:error, {:live_redirect, %{to: "/playground", flash: flash}}} =
             live(conn, "/playground?source=" <> over)

    assert flash["error"] =~ "invalid or expired"
  end
end
