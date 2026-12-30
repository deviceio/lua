defmodule DemoWeb.Plugs.PlacesTest do
  # Each test takes its own address, so that they do not share places. Some
  # change the one gate, so they do not run beside others.
  use DemoWeb.ConnCase, async: false

  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest

  alias DemoWeb.Plugs.Visitor
  alias Website.RunGate

  defp from(address), do: put_req_header(build_conn(), "fly-client-ip", address)

  # Changes the running gate for one test.
  defp gate_with(change) do
    before = :sys.get_state(RunGate)
    :sys.replace_state(RunGate, change)

    on_exit(fn ->
      :sys.replace_state(RunGate, fn state ->
        Map.merge(state, Map.take(before, [:memory, :open_bytes, :max_open, :idle_ms]))
      end)
    end)
  end

  # Puts the machine under the pressure at which one visitor's limit applies,
  # short of the one at which nothing more is opened.
  defp press do
    gate_with(&%{&1 | open_bytes: 100, memory: fn -> 60 end})
  end

  # Fills an address's places of one kind from processes that only hold them.
  defp fill(address, kind) do
    key = Visitor.key(from(address))
    limit = RunGate.limits().max_open[kind].per_key
    test = self()

    for _ <- 1..limit do
      pid =
        spawn(fn ->
          :ok = RunGate.enter(kind, key)
          send(test, {:entered, self()})
          Process.sleep(:infinity)
        end)

      on_exit(fn -> Process.exit(pid, :kill) end)
      assert_receive {:entered, ^pid}
      pid
    end

    key
  end

  test "a request gives its place back" do
    conn = from("198.51.100.10")
    assert conn |> get(~p"/about") |> html_response(200)
    assert RunGate.open(RunGate, Visitor.key(conn)).request == 0
  end

  test "a crowd behind one address is let in while the machine is idle" do
    fill("198.51.100.30", :request)

    assert get(from("198.51.100.30"), ~p"/about").status == 200
    assert {:ok, _view, _html} = live(from("198.51.100.30"), ~p"/playground/hello")
  end

  test "a request over the address's limit is refused, politely" do
    press()
    fill("198.51.100.11", :request)

    conn = get(from("198.51.100.11"), ~p"/playground")

    assert html_response(conn, 429) =~ "Too many pages are open"
    # It asks for the same address again by itself.
    assert conn.resp_body =~ ~r/<meta http-equiv="refresh" content="\d+">/
    assert get_resp_header(conn, "retry-after") == ["10"]
    assert get_resp_header(conn, "connection") == ["close"]
    assert from("198.51.100.12") |> get(~p"/about") |> html_response(200)
  end

  test "the health check and static files need no place" do
    fill("198.51.100.13", :request)

    assert get(from("198.51.100.13"), ~p"/health").status == 200
    assert get(from("198.51.100.13"), "/robots.txt").status == 200
  end

  test "the development code reloader needs no place, however many tabs hold it" do
    fill("198.51.100.16", :request)

    conn = from("198.51.100.16") |> Map.put(:path_info, ["phoenix", "live_reload", "socket"])
    refute DemoWeb.Plugs.Places.call(conn, & &1).halted
  end

  test "a live page there is no place for is sent away and brought back" do
    gate_with(&put_in(&1.max_open.page.total, 0))

    for path <- [~p"/playground/hello", ~p"/tour", ~p"/memory", ~p"/reference/opcodes"] do
      conn = from("198.51.100.14")
      to = "/full?" <> URI.encode_query(reason: "site", to: path)

      assert {:error, {:redirect, %{to: ^to}}} = live(conn, path)
    end

    conn = get(from("198.51.100.14"), "/full?reason=site&to=%2Fplayground%2Fhello")
    assert html_response(conn, 200) =~ "The site is busy"
    assert conn.resp_body =~ ~r/content="\d+;url=\/playground\/hello"/
    refute conn.resp_body =~ "<script"
  end

  test "the page that says why takes no place and leads only to this site" do
    press()
    fill("198.51.100.31", :request)

    for to <- ["https://example.com/", "//example.com", "/\\example.com", "/a\"><b>"] do
      conn = get(from("198.51.100.31"), "/full?" <> URI.encode_query(reason: "full", to: to))

      assert html_response(conn, 200) =~ ~r/content="\d+;url=\/"/
      refute conn.resp_body =~ "example.com"
    end
  end

  test "a page closed to make room says so, and comes back when there is room" do
    {:ok, view, _html} = live(from("198.51.100.32"), ~p"/playground/hello")

    send(view.pid, {RunGate, :evicted})

    to = "/full?reason=idle&to=%2Fplayground%2Fhello"
    assert_redirect(view, to)

    gate_with(&put_in(&1.max_open.page.total, 0))
    conn = get(from("198.51.100.32"), to)
    body = html_response(conn, 200)
    assert body =~ "This page was closed"
    assert body =~ "It comes back by itself when there is room"
    refute body =~ "had not been used"
    # It asks again for this page, not for the one that would close another's.
    assert body =~ ~r/<meta http-equiv="refresh" content="\d+">/

    gate_with(&put_in(&1.max_open.page.total, 1_500))
    assert redirected_to(get(from("198.51.100.32"), to)) == "/playground/hello"
  end

  test "IPv6 addresses are one block by their first 48 bits" do
    block = &Visitor.block(from(&1))

    assert block.("2001:db8:1:2::1") == block.("2001:db8:1:ffff::1")
    refute block.("2001:db8:1::1") == block.("2001:db8:2::1")
    refute Visitor.key(from("2001:db8:1:2::1")) == Visitor.key(from("2001:db8:1:3::1"))
    assert block.("198.51.100.1") == Visitor.key(from("198.51.100.1"))
  end

  test "without a trusted address nobody is held to one visitor's limit" do
    press()
    Application.put_env(:website, :trust_fly_client_ip, false)
    Application.put_env(:website, :peer_is_visitor, false)

    on_exit(fn ->
      Application.put_env(:website, :trust_fly_client_ip, true)
      Application.delete_env(:website, :peer_is_visitor)
    end)

    assert Visitor.client(from("198.51.100.33")) == nil

    for _ <- 1..(RunGate.limits().max_open.request.per_key + 1) do
      pid =
        spawn(fn ->
          :ok = RunGate.enter(:request, Visitor.client(build_conn()))
          Process.sleep(:infinity)
        end)

      on_exit(fn -> Process.exit(pid, :kill) end)
    end

    assert get(build_conn(), ~p"/about").status == 200
  end

  test "a gate that does not answer lets visitors in" do
    :sys.suspend(RunGate)
    on_exit(fn -> :sys.resume(RunGate) end)

    log =
      capture_log(fn ->
        started = System.monotonic_time(:millisecond)
        assert get(from("198.51.100.34"), ~p"/about").status == 200
        assert System.monotonic_time(:millisecond) - started < 2_000
        assert get(from("198.51.100.34"), ~p"/health").status == 200
      end)

    assert log =~ "RunGate did not answer"
  end

  test "an open live page holds a place" do
    conn = from("198.51.100.15")
    key = Visitor.key(conn)
    {:ok, view, _html} = live(conn, ~p"/playground/hello")
    assert RunGate.open(RunGate, key).page == 1

    GenServer.stop(view.pid)
    assert RunGate.open(RunGate, key).page == 0
  end

  test "a page tells the gate it is in use once in a while, not at every event" do
    {:ok, view, _html} = live(from("198.51.100.40"), ~p"/playground/hello")

    touched = fn ->
      render(view)
      :sys.get_state(RunGate).places[{view.pid, :page}].touched
    end

    at_mount = touched.()
    Process.sleep(5)
    for _ <- 1..20, do: render_hook(view, "source-changed", %{"source" => "return 1"})
    assert touched.() == at_mount

    # As if the last telling were long ago.
    :sys.replace_state(view.pid, fn state ->
      put_in(state.socket.private[:place_touched], System.monotonic_time(:millisecond) - 10_000)
    end)

    render_hook(view, "source-changed", %{"source" => "return 2"})
    assert touched.() > at_mount
  end

  describe "over a real connection" do
    setup do
      server =
        start_supervised!(
          {Bandit, plug: DemoWeb.Endpoint, ip: {127, 0, 0, 1}, port: 0, startup_log: false}
        )

      {:ok, {_, port}} = ThousandIsland.listener_info(server)
      %{port: port}
    end

    defp upgrade(port, address, query \\ "", headers \\ []) do
      {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])

      :ok =
        :gen_tcp.send(socket, [
          "GET /live/websocket?vsn=2.0.0#{query} HTTP/1.1\r\n",
          "host: localhost\r\n",
          "fly-client-ip: #{address}\r\n",
          "connection: Upgrade\r\nupgrade: websocket\r\n",
          "sec-websocket-version: 13\r\n",
          "sec-websocket-key: dGhlIHNhbXBsZSBub25jZQ==\r\n",
          headers,
          "\r\n"
        ])

      {:ok, "HTTP/1.1 " <> <<status::binary-size(3), _::binary>>} =
        :gen_tcp.recv(socket, 0, 5_000)

      {socket, status}
    end

    # What the browser sends to bring a page it was served to life: one text
    # frame, masked as a client's must be, here with a mask that changes nothing.
    defp join(socket, html, url) do
      [_, id, session, static] =
        Regex.run(
          ~r/id="(phx-[^"]+)" data-phx-main[^>]* data-phx-session="([^"]+)" data-phx-static="([^"]+)"/,
          html
        )

      message =
        Jason.encode!([
          "1",
          "1",
          "lv:" <> id,
          "phx_join",
          %{url: url, params: %{_mounts: 0}, session: session, static: static}
        ])

      :ok =
        :gen_tcp.send(socket, [
          <<0x81, 1::1, 126::7, byte_size(message)::16, 0::32>>,
          message
        ])
    end

    test "a page on a socket is counted for the address the socket came from", %{port: port} do
      page =
        Req.get!("http://127.0.0.1:#{port}/playground/hello",
          headers: [{"fly-client-ip", "198.51.100.23"}]
        )

      [cookie | _] = page.headers["set-cookie"]
      [cookie | _] = String.split(cookie, ";")
      [_, token] = Regex.run(~r/name="csrf-token" content="([^"]+)"/, page.body)

      {socket, "101"} =
        upgrade(port, "198.51.100.24", "&_csrf_token=#{URI.encode_www_form(token)}", [
          "cookie: #{cookie}\r\n"
        ])

      join(socket, page.body, "http://localhost:#{port}/playground/hello")

      key = Visitor.key(from("198.51.100.24"))
      wait_for_page(key, 1)
      assert RunGate.open(RunGate, Visitor.key(from("198.51.100.23"))).page == 0

      :gen_tcp.close(socket)
      wait_for_page(key, 0)
    end

    defp wait_for_page(key, expected, tries \\ 500) do
      case RunGate.open(RunGate, key).page do
        ^expected -> :ok
        other when tries == 0 -> flunk("#{other} pages held, not #{expected}")
        _ -> Process.sleep(10) && wait_for_page(key, expected, tries - 1)
      end
    end

    defp held(key, expected, tries \\ 500) do
      case RunGate.open(RunGate, key).socket do
        ^expected -> :ok
        other when tries == 0 -> flunk("#{other} sockets held, not #{expected}")
        _ -> Process.sleep(10) && held(key, expected, tries - 1)
      end
    end

    test "a socket holds a place until it closes", %{port: port} do
      key = Visitor.key(from("198.51.100.20"))

      {socket, "101"} = upgrade(port, "198.51.100.20")
      held(key, 1)

      :gen_tcp.close(socket)
      held(key, 0)
    end

    test "a socket that has sat unused is closed to make room", %{port: port} do
      gate_with(&put_in(%{&1 | idle_ms: 0}.max_open.socket.total, 1))

      key = Visitor.key(from("198.51.100.35"))
      {first, "101"} = upgrade(port, "198.51.100.35")
      held(key, 1)

      {_second, "101"} = upgrade(port, "198.51.100.36")

      # A close frame.
      assert {:ok, <<0x88, _::binary>>} = :gen_tcp.recv(first, 0, 2_000)
      held(key, 0)
    end

    test "one address's many sockets refuse it nothing while there is room", %{port: port} do
      press()
      key = Visitor.key(from("198.51.100.21"))

      sockets = for _ <- 1..65, do: elem(upgrade(port, "198.51.100.21"), 1)

      assert Enum.all?(sockets, &(&1 == "101"))
      held(key, 65)
    end
  end
end
