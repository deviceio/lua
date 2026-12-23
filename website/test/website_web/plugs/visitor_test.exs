defmodule DemoWeb.Plugs.VisitorTest do
  use ExUnit.Case, async: true

  import Phoenix.ConnTest
  import Plug.Conn

  alias DemoWeb.Plugs.Visitor

  defp visitor(headers) do
    conn =
      Enum.reduce(headers, build_conn(), fn value, conn ->
        %{conn | req_headers: conn.req_headers ++ [{"fly-client-ip", value}]}
      end)

    conn
    |> Plug.Test.init_test_session(%{})
    |> Visitor.call(Visitor.init([]))
    |> get_session("visitor")
  end

  test "every address of one IPv6 /64 is one visitor" do
    one = visitor(["2001:db8:1:2::1"])

    assert visitor(["2001:db8:1:2:ffff:ffff:ffff:ffff"]) == one
    assert visitor(["2001:0DB8:0001:0002:0:0:0:9"]) == one
    refute visitor(["2001:db8:1:3::1"]) == one
  end

  test "IPv4 addresses are told apart whole" do
    refute visitor(["203.0.113.7"]) == visitor(["203.0.113.8"])
  end

  test "an IPv4 address written as IPv6 is the same IPv4 visitor" do
    assert visitor(["::ffff:203.0.113.7"]) == visitor(["203.0.113.7"])
    refute visitor(["::ffff:203.0.113.8"]) == visitor(["::ffff:203.0.113.7"])
  end

  test "the value nearest the server counts" do
    assert visitor(["198.51.100.1", "203.0.113.7"]) == visitor(["203.0.113.7"])
  end

  test "without the header the peer address is used, and nonsense is still one visitor" do
    assert visitor([]) == visitor(["127.0.0.1"])
    assert visitor(["not an address"]) == visitor(["not an address"])
  end
end
