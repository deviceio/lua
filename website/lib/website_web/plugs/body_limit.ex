defmodule DemoWeb.Plugs.BodyLimit do
  @moduledoc """
  Refuses a request body larger than any message the site's editors send.

  The long-poll fallback carries the same messages as the socket, so it has
  the same limit. The reference page's Run sends less, and is held to that. An endpoint takes this with `@before_compile`, because a
  plug declared in an endpoint runs after its sockets have been dispatched.
  """

  import Plug.Conn

  @max_bytes 262_144

  # Run sends a name and a source. A browser writes a byte of the source as six
  # at most (`\u0001`), and sends no more than one character over the source
  # limit, so that the server can say it is too long. The rest is the name and
  # the JSON around them.
  @run_max_bytes 6 * (Website.ClientInput.max_source_bytes() + 1) + 200

  @doc "The largest body of a request to run an example of the reference page."
  def run_max_bytes, do: @run_max_bytes

  @doc "The largest message a browser may send, over either transport."
  def max_bytes, do: @max_bytes

  def init(opts), do: opts

  def call(conn, _opts) do
    limit = limit(conn.path_info)

    cond do
      # A body whose length is not declared cannot be judged before it is read.
      undeclared_length?(conn) ->
        refuse(conn, 411)

      Enum.any?(get_req_header(conn, "content-length"), &too_long?(&1, limit)) ->
        refuse(conn, 413)

      true ->
        conn
    end
  end

  # HTTP/2 can carry a body with neither header, so a method that has a body
  # must declare its length.
  defp undeclared_length?(conn) do
    get_req_header(conn, "transfer-encoding") != [] or
      (conn.method in ["POST", "PUT", "PATCH"] and get_req_header(conn, "content-length") == [])
  end

  # The router decodes each segment before it matches, so this does too.
  defp limit([_, _, _] = path_info) do
    case Enum.map(path_info, &URI.decode/1) do
      ["reference", "stdlib", "run"] -> @run_max_bytes
      _ -> @max_bytes
    end
  end

  defp limit(_path_info), do: @max_bytes

  defp too_long?(length, limit) do
    case Integer.parse(length) do
      {bytes, ""} -> bytes > limit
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
