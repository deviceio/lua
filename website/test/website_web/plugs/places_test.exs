defmodule DemoWeb.Plugs.PlacesTest do
  # Each test takes its own address, so that they do not share places.
  use DemoWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias DemoWeb.Plugs.Visitor
  alias Website.RunGate

  defp from(address), do: put_req_header(build_conn(), "fly-client-ip", address)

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

  test "a request over the address's limit is refused, politely" do
    fill("198.51.100.11", :request)

    conn = get(from("198.51.100.11"), ~p"/playground")

    assert html_response(conn, 429) =~ "Too many pages are open"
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

  test "a live page over the address's limit is sent to the page that says why" do
    fill("198.51.100.14", :page)

    for path <- [~p"/playground/hello", ~p"/tour", ~p"/memory", ~p"/reference/opcodes"] do
      assert {:error, {:redirect, %{to: "/full?reason=network"}}} =
               live(from("198.51.100.14"), path)
    end

    conn = get(from("198.51.100.14"), "/full?reason=network")
    assert html_response(conn, 200) =~ "Too many pages are open"
    refute conn.resp_body =~ "<script"
  end

  test "an open live page holds a place" do
    conn = from("198.51.100.15")
    key = Visitor.key(conn)
    {:ok, view, _html} = live(conn, ~p"/playground/hello")
    assert RunGate.open(RunGate, key).page == 1

    GenServer.stop(view.pid)
    assert RunGate.open(RunGate, key).page == 0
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

    test "a socket over the address's limit is refused", %{port: port} do
      fill("198.51.100.21", :socket)

      assert {_, "429"} = upgrade(port, "198.51.100.21")
      assert {_, "101"} = upgrade(port, "198.51.100.22")
    end
  end
end
