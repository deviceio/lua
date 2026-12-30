defmodule DemoWeb.Plugs.Visitor do
  @moduledoc """
  Keeps a hash of the visitor's address in the session, for the pages that cap
  how much one address may hold on the server.

  Behind Fly's proxy the address is the one in `fly-client-ip`, which the proxy
  sets on every request it passes on, and nothing outside reaches this server
  but through it. Anywhere else a client could write that header itself, so it
  is read only where `:trust_fly_client_ip` is set, and the peer's address is
  used otherwise. Where the peer is Fly's proxy and not the visitor
  (`:peer_is_visitor` is false), an address that cannot be read from the header
  is not known.
  """
  @behaviour Plug

  import Bitwise
  import Plug.Conn

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts), do: put_session(conn, "visitor", key(conn))

  @doc "The hash that stands for the address a request comes from."
  @spec key(Plug.Conn.t()) :: String.t()
  def key(conn), do: hash(network(address(conn), 4))

  @doc """
  The same hash, or `nil` when the request does not say whose it is. What is
  limited per visitor is left to the site's limits then, since every visitor
  would share one.
  """
  @spec client(Plug.Conn.t()) :: String.t() | nil
  def client(conn), do: if(known?(conn), do: key(conn))

  @doc """
  The same for the block of addresses `client/1`'s is one of: a /48 of IPv6,
  which one network is often given whole, and the address itself for IPv4. It
  says whose pages to close when the site is full, and refuses nobody.
  """
  @spec block(Plug.Conn.t()) :: String.t() | nil
  def block(conn), do: if(known?(conn), do: hash(network(address(conn), 3)))

  defp known?(conn),
    do: !!(from_proxy(conn) || Application.get_env(:website, :peer_is_visitor, true))

  defp hash(network),
    do: :sha256 |> :crypto.hash(network) |> binary_part(0, 8) |> Base.encode16()

  defp address(conn),
    do: from_proxy(conn) || conn.remote_ip |> :inet.ntoa() |> to_string()

  # The last value is the one nearest this server, should there ever be two.
  defp from_proxy(conn) do
    with true <- Application.get_env(:website, :trust_fly_client_ip, false),
         [_ | _] = values <- get_req_header(conn, "fly-client-ip"),
         value = List.last(values),
         {:ok, _} <- :inet.parse_strict_address(String.to_charlist(value)) do
      value
    else
      _ -> nil
    end
  end

  # An IPv6 customer is given at least a /64 and can use any address in it, so
  # that is what counts as one visitor. An IPv4 address counts whole, however
  # it is written.
  defp network(address, words) do
    case :inet.parse_strict_address(String.to_charlist(address)) do
      {:ok, {0, 0, 0, 0, 0, 0xFFFF, high, low}} ->
        "#{high >>> 8}.#{high &&& 0xFF}.#{low >>> 8}.#{low &&& 0xFF}"

      {:ok, {_, _, _, _, _, _, _, _} = ipv6} ->
        prefix = ipv6 |> Tuple.to_list() |> Enum.take(words) |> Enum.join(":")
        "#{prefix}::/#{words * 16}"

      {:ok, ipv4} ->
        ipv4 |> :inet.ntoa() |> to_string()
    end
  end
end
