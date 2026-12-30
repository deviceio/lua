defmodule DemoWeb.Plugs.Places do
  @moduledoc """
  Holds a place in `Website.RunGate` for every request being answered and every
  socket connected, and refuses what there is no place for.

  A request's place is given back once its response is sent. A socket keeps
  its place: the process that answered the upgrade is the one that then serves
  the socket, and the place ends with it.

  The health check and static files take no place, and neither does the code
  reloader that development pages stay connected to. An endpoint takes this with
  `@before_compile`, because a plug declared in an endpoint runs after its
  sockets have been dispatched.
  """

  import Plug.Conn

  alias DemoWeb.Plugs.Visitor
  alias Website.RunGate

  @doc "Runs `next` on `conn` in a place, if there is one."
  def call(conn, next) do
    case kind(conn) do
      nil -> next.(conn)
      kind -> within(conn, kind, next)
    end
  end

  defp kind(%{path_info: []}), do: :request
  defp kind(%{path_info: ["health"]}), do: nil
  defp kind(%{path_info: ["live", "websocket"]}), do: :socket
  defp kind(%{path_info: ["phoenix", "live_reload" | _]}), do: nil

  defp kind(%{path_info: [first | _]}),
    do: if(first in DemoWeb.static_paths(), do: nil, else: :request)

  defp within(conn, kind, next) do
    case RunGate.enter(kind, Visitor.key(conn)) do
      :ok -> hold(conn, kind, next)
      {:error, reason} -> refuse(conn, reason)
    end
  end

  # The connection's process goes on to other requests, so the place is given
  # back here and not left to the process's end.
  defp hold(conn, kind, next) do
    next.(conn)
  catch
    class, reason ->
      RunGate.leave(kind)
      :erlang.raise(class, reason, __STACKTRACE__)
  else
    %{state: :upgraded} = conn ->
      conn

    conn ->
      RunGate.leave(kind)
      conn
  end

  @doc "The page that says why there was no place."
  @spec page(:too_many | :full) :: String.t()
  def page(reason) do
    """
    <!DOCTYPE html>
    <html lang="en">
    <head>
    <meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1">
    <title>#{title(reason)}</title>
    <style>
    body { font-family: system-ui, sans-serif; max-width: 32rem; margin: 4rem auto; padding: 0 1rem; line-height: 1.5 }
    @media (prefers-color-scheme: dark) { body { background: #1d232a; color: #e5e7eb } a { color: #93c5fd } }
    </style>
    </head>
    <body>
    <h1>#{title(reason)}</h1>
    <p>#{advice(reason)}</p>
    <p><a href="/">Back to the start</a></p>
    </body>
    </html>
    """
  end

  defp title(:too_many), do: "Too many pages are open"
  defp title(:full), do: "The site is busy"

  defp advice(:too_many),
    do:
      "Your network has as many pages of this site open as one network may. " <>
        "Close one, then go back or reload."

  defp advice(:full),
    do: "The site has as many pages open as it can hold. Try again in a minute."

  defp refuse(conn, reason) do
    conn =
      case get_http_protocol(conn) do
        :"HTTP/2" -> conn
        _ -> put_resp_header(conn, "connection", "close")
      end

    conn
    |> put_resp_content_type("text/html")
    |> put_resp_header("retry-after", "10")
    |> put_resp_header("cache-control", "no-store")
    |> send_resp(if(reason == :too_many, do: 429, else: 503), page(reason))
    |> halt()
  end

  defmacro __before_compile__(_env) do
    quote do
      defoverridable call: 2

      def call(conn, opts),
        do: DemoWeb.Plugs.Places.call(conn, &super(&1, opts))
    end
  end
end
