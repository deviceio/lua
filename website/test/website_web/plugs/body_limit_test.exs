defmodule DemoWeb.Plugs.BodyLimitTest do
  # The server tests start a real listener in front of the endpoint.
  use ExUnit.Case, async: false

  import Plug.Conn
  import Plug.Test

  alias DemoWeb.Plugs.BodyLimit

  defmodule Router do
    use Phoenix.Router

    pipeline :json_body do
      plug Plug.Parsers, parsers: [:json], json_decoder: Jason
    end

    scope "/" do
      pipe_through :json_body

      post "/run", DemoWeb.Plugs.BodyLimitTest.Echo, [], metadata: %{max_body_bytes: 64}
    end

    post "/plain", DemoWeb.Plugs.BodyLimitTest.Echo, []
  end

  defmodule Echo do
    def init(opts), do: opts
    def call(conn, _opts), do: send_resp(conn, 200, Jason.encode!(conn.body_params))
  end

  defp request(method, path, body) do
    method
    |> conn(path, body)
    |> put_req_header("content-type", "application/json")
    |> put_req_header("content-length", Integer.to_string(byte_size(body)))
    |> BodyLimit.call(router: Router)
  end

  describe "a route that declares a size" do
    test "takes a body up to it and parses it" do
      conn = request(:post, "/run", ~s({"a":1}))
      refute conn.halted

      conn = Router.call(conn, Router.init([]))
      assert conn.status == 200
      assert conn.body_params == %{"a" => 1}
    end

    test "refuses a longer one" do
      conn = request(:post, "/run", String.duplicate("1", 65))

      assert conn.halted
      assert conn.status == 413
    end

    test "takes none by another method" do
      assert request(:put, "/run", "1").status == 413
    end
  end

  test "a route that declares no size takes no body" do
    assert request(:post, "/plain", "1").status == 413
  end

  test "an empty body is let through to be answered as usual" do
    refute request(:post, "/plain", "").halted
  end

  describe "over a connection to the server" do
    setup do
      server =
        start_supervised!(
          {Bandit, plug: DemoWeb.Endpoint, ip: {127, 0, 0, 1}, port: 0, startup_log: false}
        )

      {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
      {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])

      %{socket: socket}
    end

    # None of the declared body is ever sent. An answer that arrives, followed
    # by the server closing the connection, shows that it neither parsed the
    # body nor waited to read it.
    for {method, path} <- [
          {"POST", "/no/such/page"},
          {"POST", "/about"},
          {"GET", "/about"},
          {"GET", "/playground"},
          {"DELETE", "/health"},
          {"POST", "/live/websocket"},
          {"GET", "/live/longpoll"},
          {"POST", "/live/longpoll"}
        ] do
      test "#{method} #{path} refuses a JSON body without reading it", %{socket: socket} do
        :ok =
          :gen_tcp.send(socket, """
          #{unquote(method)} #{unquote(path)} HTTP/1.1\r
          host: localhost\r
          content-type: application/json\r
          content-length: 200000\r
          \r
          """)

        response = receive_until_closed(socket, "")

        assert response =~ "HTTP/1.1 413"
        assert response =~ "connection: close"
      end
    end

    test "there is no long-poll transport to open a session on", %{socket: socket} do
      :ok =
        :gen_tcp.send(socket, "GET /live/longpoll?vsn=2.0.0 HTTP/1.1\r\nhost: localhost\r\n\r\n")

      assert {:ok, response} = :gen_tcp.recv(socket, 0, 30_000)
      assert response =~ "HTTP/1.1 404"
      refute response =~ "token"
    end

    test "the LiveView socket takes a websocket", %{socket: socket} do
      :ok =
        :gen_tcp.send(socket, """
        GET /live/websocket?vsn=2.0.0 HTTP/1.1\r
        host: localhost\r
        upgrade: websocket\r
        connection: Upgrade\r
        sec-websocket-key: dGhlIHNhbXBsZSBub25jZQ==\r
        sec-websocket-version: 13\r
        \r
        """)

      assert {:ok, response} = :gen_tcp.recv(socket, 0, 30_000)
      assert response =~ "HTTP/1.1 101"
    end

    test "a request without a body keeps the connection", %{socket: socket} do
      for _ <- 1..2 do
        :ok = :gen_tcp.send(socket, "GET /health HTTP/1.1\r\nhost: localhost\r\n\r\n")
        assert {:ok, response} = :gen_tcp.recv(socket, 0, 30_000)
        assert response =~ "HTTP/1.1 200"
      end
    end
  end

  defp receive_until_closed(socket, received) do
    case :gen_tcp.recv(socket, 0, 30_000) do
      {:ok, data} -> receive_until_closed(socket, received <> data)
      {:error, :closed} -> received
    end
  end
end
