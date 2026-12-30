defmodule DemoWeb.Plugs.Places do
  @moduledoc """
  Holds a place in `Website.RunGate` for every request being answered and every
  socket connected, and refuses what there is no place for.

  A request's place is given back once its response is sent. A socket keeps
  its place: the process that answered the upgrade is the one that then serves
  the socket, and the place ends with it.

  The health check, the page that says why there was no place and static files
  take no place, and neither does the code reloader that development pages stay
  connected to. An endpoint takes this with `@before_compile`, because a plug
  declared in an endpoint runs after its sockets have been dispatched. It goes
  before `DemoWeb.Plugs.BodyLimit`, which then runs first: a body has arrived
  before its request takes a place, so a slow sender holds none.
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
  defp kind(%{path_info: [page]}) when page in ["health", "full"], do: nil
  defp kind(%{path_info: ["live", "websocket"]}), do: :socket
  defp kind(%{path_info: ["phoenix", "live_reload" | _]}), do: nil

  defp kind(%{path_info: [first | _]}),
    do: if(first in DemoWeb.static_paths(), do: nil, else: :request)

  defp within(conn, kind, next) do
    case RunGate.enter(kind, Visitor.client(conn), RunGate, group: Visitor.block(conn)) do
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

  @doc """
  The page that says why there was no place. It tries again by itself, at
  `back` if given and else at its own address, after a wait that differs from
  one visitor to the next so that they do not all return together. A page that
  was closed to make room asks for itself again, and is sent `back` once the
  site has room (`DemoWeb.PageController.full/2`).
  """
  @spec page(:too_many | :full | :idle, String.t() | nil) :: String.t()
  def page(reason, back \\ nil) do
    href = back && Plug.HTML.html_escape(back)

    """
    <!DOCTYPE html>
    <html lang="en">
    <head>
    <meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1">
    #{refresh(reason, href)}
    <title>#{title(reason)}</title>
    <style>
    body { font-family: system-ui, sans-serif; max-width: 32rem; margin: 4rem auto; padding: 0 1rem; line-height: 1.5 }
    @media (prefers-color-scheme: dark) { body { background: #1d232a; color: #e5e7eb } a { color: #93c5fd } }
    </style>
    </head>
    <body>
    <h1>#{title(reason)}</h1>
    <p>#{advice(reason)}</p>
    <p>#{if href, do: ~s(<a href="#{href}">Go back to the page</a> &middot; )}<a href="/">Back to the start</a></p>
    </body>
    </html>
    """
  end

  # Going straight back would close somebody else's page.
  defp refresh(:idle, _href), do: refresh(:full, nil)

  defp refresh(_reason, href) do
    url = if href, do: ";url=#{href}"
    ~s(<meta http-equiv="refresh" content="#{7 + :rand.uniform(8)}#{url}">)
  end

  defp title(:too_many), do: "Too many pages are open"
  defp title(:full), do: "The site is busy"
  defp title(:idle), do: "This page was closed"

  defp advice(:too_many),
    do:
      "The site is busy, and your network already has as many pages of it open as one " <>
        "network may at such a time. This page will try again by itself."

  defp advice(:full),
    do: "The site has as many pages open as it can hold. This page will try again by itself."

  defp advice(:idle),
    do:
      "The site was full, so this page was closed to make room. It comes back by itself " <>
        "when there is room."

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
