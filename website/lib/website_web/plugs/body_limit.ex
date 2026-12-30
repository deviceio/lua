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

  A body that a route does take is read here, before the request reaches
  anything that holds a place for it, and within `:body_timeout_ms` for the
  whole of it (a limit of the HTTP/1 server that is per read unless the body is
  asked for in one piece). The route's parser takes it from `read_stored_body/2`:

      plug Plug.Parsers, body_reader: {DemoWeb.Plugs.BodyLimit, :read_stored_body, []}, ...

  An endpoint takes this with `@before_compile`, because a plug declared in an
  endpoint runs after its sockets have been dispatched.
  """

  import Plug.Conn

  # Development tools that read their own bodies.
  @dev_prefixes if Mix.env() == :dev, do: ["dev", "tidewave"], else: []

  @body_timeout_ms 10_000

  def init(opts), do: opts

  def call(conn, opts) do
    cond do
      # A body whose length is not declared cannot be judged before it is read.
      undeclared_length?(conn) -> refuse(conn, 411)
      empty?(conn) -> conn
      true -> judge(conn, Keyword.get(opts, :router, DemoWeb.Router))
    end
  end

  @doc "The body read by `call/2`, for `Plug.Parsers` to parse."
  def read_stored_body(%{private: %{stored_body: body}} = conn, _opts) when is_binary(body),
    do: {:ok, body, put_private(conn, :stored_body, nil)}

  def read_stored_body(conn, opts), do: read_body(conn, opts)

  # HTTP/2 can carry a body with neither header, so a method that has a body
  # must declare its length.
  defp undeclared_length?(conn) do
    get_req_header(conn, "transfer-encoding") != [] or
      (conn.method in ["POST", "PUT", "PATCH"] and get_req_header(conn, "content-length") == [])
  end

  defp empty?(conn), do: get_req_header(conn, "content-length") in [[], ["0"]]

  defp judge(conn, router) do
    {limit, read?} = limit(conn, router)

    cond do
      Enum.any?(get_req_header(conn, "content-length"), &longer_than?(&1, limit)) ->
        refuse(conn, 413)

      read? ->
        store_body(conn, limit)

      true ->
        conn
    end
  end

  # All of it in one read, so that the time limit is on the whole body and not
  # on each piece of one that trickles in. The server answers a late one 408.
  defp store_body(conn, limit) do
    timeout = Application.get_env(:website, :body_timeout_ms, @body_timeout_ms)

    case read_body(conn, length: limit, read_length: limit, read_timeout: timeout) do
      {:ok, body, conn} -> put_private(conn, :stored_body, body)
      {:more, _, conn} -> refuse(conn, 413)
      {:error, _} -> refuse(conn, 408)
    end
  end

  defp longer_than?(length, limit) do
    case Integer.parse(length) do
      {bytes, ""} -> bytes > limit
      _ -> true
    end
  end

  # The largest body the request may have, and whether to read it here.
  if @dev_prefixes != [] do
    defp limit(%{path_info: [prefix | _]}, _router) when prefix in @dev_prefixes,
      do: {262_144, false}
  end

  defp limit(conn, router) do
    case Phoenix.Router.route_info(router, conn.method, conn.path_info, conn.host) do
      %{max_body_bytes: bytes} -> {bytes, true}
      _ -> {0, false}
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
