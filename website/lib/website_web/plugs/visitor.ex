defmodule DemoWeb.Plugs.Visitor do
  @moduledoc """
  Keeps a hash of the visitor's address in the session, for the pages that cap
  how much one address may hold on the server.
  """
  @behaviour Plug

  import Bitwise
  import Plug.Conn

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts) do
    # Fly's proxy sets this header itself, so a visitor cannot choose it there.
    # The last value is the one nearest this server, should there ever be two.
    address =
      case get_req_header(conn, "fly-client-ip") do
        [] -> conn.remote_ip |> :inet.ntoa() |> to_string()
        values -> List.last(values)
      end

    put_session(
      conn,
      "visitor",
      :sha256 |> :crypto.hash(network(address)) |> binary_part(0, 8) |> Base.encode16()
    )
  end

  # An IPv6 customer is given at least a /64 and can use any address in it, so
  # that is what counts as one visitor. An IPv4 address counts whole, however
  # it is written.
  defp network(address) do
    case :inet.parse_strict_address(String.to_charlist(address)) do
      {:ok, {0, 0, 0, 0, 0, 0xFFFF, high, low}} ->
        "#{high >>> 8}.#{high &&& 0xFF}.#{low >>> 8}.#{low &&& 0xFF}"

      {:ok, {a, b, c, d, _, _, _, _}} ->
        "#{a}:#{b}:#{c}:#{d}::/64"

      {:ok, ipv4} ->
        ipv4 |> :inet.ntoa() |> to_string()

      {:error, _} ->
        address
    end
  end
end
