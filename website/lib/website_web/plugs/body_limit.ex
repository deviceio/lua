defmodule DemoWeb.Plugs.BodyLimit do
  @moduledoc """
  Refuses a request body larger than any message the site's editors send.

  The long-poll fallback carries the same messages as the socket, so it has
  the same limit. An endpoint takes this with `@before_compile`, because a
  plug declared in an endpoint runs after its sockets have been dispatched.
  """

  import Plug.Conn

  @max_bytes 262_144

  @doc "The largest message a browser may send, over either transport."
  def max_bytes, do: @max_bytes

  def init(opts), do: opts

  def call(conn, _opts) do
    cond do
      # A body whose length is not declared cannot be judged before it is read.
      undeclared_length?(conn) -> refuse(conn, 411)
      Enum.any?(get_req_header(conn, "content-length"), &too_long?/1) -> refuse(conn, 413)
      true -> conn
    end
  end

  # HTTP/2 can carry a body with neither header, so a method that has a body
  # must declare its length.
  defp undeclared_length?(conn) do
    get_req_header(conn, "transfer-encoding") != [] or
      (conn.method in ["POST", "PUT", "PATCH"] and get_req_header(conn, "content-length") == [])
  end

  defp too_long?(length) do
    case Integer.parse(length) do
      {bytes, ""} -> bytes > @max_bytes
      _ -> true
    end
  end

  defp refuse(conn, status), do: conn |> send_resp(status, "") |> halt()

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
