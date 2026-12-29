defmodule DemoWeb.Plugs.BodyLimit do
  @moduledoc """
  Refuses a request body that the request's route has no use for.

  A request takes no body unless it is listed here or its route declares a
  size. A refusal is made from the request's headers, so none of the body is
  read, and it closes the connection, so the server does not drain the rest.

  A route that needs a body declares the largest one it takes, and parses it
  in its own pipeline:

      pipeline :json_body do
        plug Plug.Parsers, parsers: [:json], json_decoder: Jason
      end

      post "/path", SomeController, :action, metadata: %{max_body_bytes: 8_192}

  In that pipeline the parser comes before `:protect_from_forgery`, which looks
  for the token among the parsed parameters.

  The long-poll fallback carries the same messages as the socket, so it has
  the same limit. An endpoint takes this with `@before_compile`, because a
  plug declared in an endpoint runs after its sockets have been dispatched.
  """

  import Plug.Conn

  @max_bytes 262_144

  # Development tools that read their own bodies.
  @dev_prefixes if Mix.env() == :dev, do: ["dev", "tidewave"], else: []

  @doc "The largest message a browser may send, over either transport."
  def max_bytes, do: @max_bytes

  def init(opts), do: opts

  def call(conn, opts) do
    cond do
      # A body whose length is not declared cannot be judged before it is read.
      undeclared_length?(conn) -> refuse(conn, 411)
      too_long?(conn, Keyword.get(opts, :router, DemoWeb.Router)) -> refuse(conn, 413)
      true -> conn
    end
  end

  # HTTP/2 can carry a body with neither header, so a method that has a body
  # must declare its length.
  defp undeclared_length?(conn) do
    get_req_header(conn, "transfer-encoding") != [] or
      (conn.method in ["POST", "PUT", "PATCH"] and get_req_header(conn, "content-length") == [])
  end

  defp too_long?(conn, router) do
    case get_req_header(conn, "content-length") do
      [] -> false
      ["0"] -> false
      lengths -> Enum.any?(lengths, &longer_than?(&1, limit(conn, router)))
    end
  end

  defp longer_than?(length, limit) do
    case Integer.parse(length) do
      {bytes, ""} -> bytes > limit
      _ -> true
    end
  end

  # The long-poll transport is a socket, which the router does not know.
  defp limit(%{method: "POST", path_info: ["live", "longpoll"]}, _router), do: @max_bytes

  if @dev_prefixes != [] do
    defp limit(%{path_info: [prefix | _]}, _router) when prefix in @dev_prefixes, do: @max_bytes
  end

  defp limit(conn, router) do
    case Phoenix.Router.route_info(router, conn.method, conn.path_info, conn.host) do
      %{max_body_bytes: bytes} -> bytes
      _ -> 0
    end
  end

  defp refuse(conn, status) do
    conn
    |> close_connection()
    |> send_resp(status, "")
    |> halt()
  end

  # An unread body is otherwise read and thrown away to keep an HTTP/1
  # connection usable. HTTP/2 does not allow the header and resets the stream.
  defp close_connection(conn) do
    case get_http_protocol(conn) do
      :"HTTP/2" -> conn
      _ -> put_resp_header(conn, "connection", "close")
    end
  end

  defmacro __before_compile__(_env) do
    quote do
      defoverridable call: 2

      def call(conn, opts) do
        case DemoWeb.Plugs.BodyLimit.call(conn, []) do
          %{halted: true} = conn -> conn
          conn -> super(conn, opts)
        end
      end
    end
  end
end
