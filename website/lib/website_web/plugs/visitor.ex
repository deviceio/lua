defmodule DemoWeb.Plugs.Visitor do
  @moduledoc """
  Keeps a hash of the visitor's address in the session, for the pages that cap
  how much one address may hold on the server.
  """
  @behaviour Plug

  import Plug.Conn

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts) do
    # Fly's proxy sets this header itself, so a visitor cannot choose it there.
    address =
      case get_req_header(conn, "fly-client-ip") do
        [ip | _] -> ip
        [] -> conn.remote_ip |> :inet.ntoa() |> to_string()
      end

    put_session(
      conn,
      "visitor",
      :sha256 |> :crypto.hash(address) |> binary_part(0, 8) |> Base.encode16()
    )
  end
end
