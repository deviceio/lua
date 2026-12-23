defmodule DemoWeb.MemoryLiveTest do
  use DemoWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Website.GcExamples

  # The site's time limits are for its own machine, and a slow one would reach
  # them first.
  @unhurried [deadline_ms: 30_000, kill_ms: 60_000]

  setup do
    limit_sessions([])
    on_exit(fn -> Application.delete_env(:website, :gc_session_limits) end)
  end

  defp limit_sessions(limits),
    do: Application.put_env(:website, :gc_session_limits, @unhurried ++ limits)

  # The session answers with a message, so wait until the page has taken it.
  defp settle(view, tries \\ 1_000) do
    html = render(view)

    cond do
      not (html =~ "loading-spinner") -> html
      tries == 0 -> flunk("the session did not answer")
      true -> Process.sleep(10) && settle(view, tries - 1)
    end
  end

  defp run(view, source, extra \\ %{}) do
    view |> form("#memory-form", %{source: source}) |> render_submit(extra)
    settle(view)
  end

  defp collect(view, mode) do
    view |> element("button[phx-value-mode=#{mode}]") |> render_click()
    settle(view)
  end

  defp tile(html, label) do
    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(~s([data-tile="#{label}"]))
    |> LazyHTML.text()
    |> String.trim()
  end

  test "a shared link fills the editor and runs nothing", %{conn: conn} do
    encoded = "shared = {}" |> :zlib.gzip() |> Base.url_encode64(padding: false)
    {:ok, view, html} = live(conn, ~p"/memory?source=#{encoded}")

    assert html =~ "shared = {}"
    assert html =~ "A script from a shared link."
    assert tile(html, "On heap") == "0"
    assert has_element?(view, "#memory-share")
  end

  test "a broken shared link says so", %{conn: conn} do
    assert {:error, {:live_redirect, %{to: "/memory", flash: flash}}} =
             live(conn, ~p"/memory?source=nope")

    assert flash["error"] =~ "invalid or expired"
  end

  test "mounts with the first example and no state", %{conn: conn} do
    {:ok, view, html} = live(conn, ~p"/memory")

    assert page_title(view) =~ "Memory"
    assert html =~ "Cache with churn"
    assert html =~ "Press Run once"
    assert tile(html, "On heap") == "0"
    assert view |> element(~s(button[phx-value-mode="minor"])) |> render() =~ "disabled"
  end

  test "has its own description", %{conn: conn} do
    assert conn |> get(~p"/memory") |> html_response(200) =~
             ~s(content="Run Lua on one state again and again)
  end

  test "steps, collects, and resets", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/memory/cycle")
    source = GcExamples.get("cycle").source

    assert tile(run(view, source), "Young") == "2"
    assert tile(run(view, source), "Unreachable") == "2"

    html = collect(view, "minor")
    assert tile(html, "Freed so far") == "2"
    assert html =~ "[:lua, :gc, :stop]"
    assert html =~ "data-freed"

    view |> element("button", "Reset") |> render_click()
    assert tile(render(view), "Freed so far") == "0"
  end

  test "shows counts instead of objects for a large heap", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/memory/records")
    html = run(view, GcExamples.get("records").source)

    assert html =~ "data-waffle"
    assert tile(html, "On heap") == "50,001"
    refute html =~ "data-node"
  end

  test "a change of settings starts a new state", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/memory/scratch")
    run(view, GcExamples.get("scratch").source)

    html =
      view |> form("#settings-form", %{mode: "auto", minor_after: "100"}) |> render_change()

    assert html =~ "A new state was made"
    assert tile(html, "On heap") == "0"

    assert tile(run(view, GcExamples.get("scratch").source, %{times: "10"}), "Freed so far") !=
             "0"
  end

  test "switching example drops the state", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/memory")
    run(view, "a = {}")

    html = view |> element("nav a", "A cycle") |> render_click()
    assert tile(html, "On heap") == "0"
    assert_push_event(view, "lua-editor:set-source", %{example_id: "cycle"})
  end

  test "a script over the limit is neither kept whole nor run", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/memory")
    long = "x = 1 " <> String.duplicate(" ", 25_000) <> "-- the end"

    html = run(view, long)
    assert html =~ "The source is over 20000 bytes."
    assert html =~ "No state yet."
    refute html =~ "-- the end"

    html = render_change(view, "source-changed", %{"source" => long})
    refute html =~ "-- the end"
  end

  test "shows an error without losing the state", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/memory")
    run(view, "a = {}")
    html = run(view, "while true do end")

    assert html =~ "data-error"
    assert tile(html, "On heap") == "1"
  end

  test "says why a session was reset", %{conn: conn} do
    limit_sessions(heap_words: 400_000)
    {:ok, view, _} = live(conn, ~p"/memory")

    html = run(view, "t = {} for i = 1, 100000 do t[i] = {} end")

    assert html =~ "Your session was reset: it used more memory"
    assert tile(html, "On heap") == "0"
  end

  test "says when every session is taken", %{conn: conn} do
    limit_sessions(vm_bytes: 1)
    {:ok, view, _} = live(conn, ~p"/memory")

    assert run(view, "a = 1") =~ "Every session is in use"
  end
end
