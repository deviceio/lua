defmodule DemoWeb.PagePlace do
  @moduledoc """
  Holds a place in `Website.RunGate` for every LiveView while it is alive, and
  sends away one there is no place for. One socket can carry many pages, so
  the sockets' places do not count them.
  """

  alias Website.RunGate

  def on_mount(:default, _params, session, socket) do
    if Phoenix.LiveView.connected?(socket) do
      key = session["visitor"] || "unknown"

      case RunGate.enter(:page, key, RunGate, via: socket.transport_pid) do
        :ok ->
          {:cont, socket}

        {:error, reason} ->
          why = if reason == :too_many, do: "network", else: "site"
          {:halt, Phoenix.LiveView.redirect(socket, to: "/full?reason=#{why}")}
      end
    else
      {:cont, socket}
    end
  end
end
