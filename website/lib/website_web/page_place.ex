defmodule DemoWeb.PagePlace do
  @moduledoc """
  Holds a place in `Website.RunGate` for every LiveView while it is alive, and
  sends away one there is no place for. One socket can carry many pages, so
  the sockets' places do not count them.

  A page is turned away once its address is known, which is in
  `handle_params`, so that the page it is sent to can bring it back. Its
  `handle_params` does not run.
  """

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView

  alias Website.RunGate

  # A path of this site, short enough to be carried in another address.
  @path ~r"\A/(?![/\\])[A-Za-z0-9_\-./~%?=&+]{0,4000}\z"

  def on_mount(:default, _params, session, socket) do
    if connected?(socket) do
      case RunGate.enter(:page, session["visitor"], RunGate, via: socket.transport_pid) do
        :ok -> {:cont, socket |> assign(:place_path, "/") |> follow()}
        {:error, reason} -> {:cont, turn_away(socket, reason)}
      end
    else
      {:cont, socket}
    end
  end

  @doc "`path`, if it is one of this site's, and else the front page."
  @spec path(term()) :: String.t()
  def path(path) when is_binary(path),
    do: if(Regex.match?(@path, path), do: path, else: "/")

  def path(_path), do: "/"

  defp full(why, path), do: "/full?" <> URI.encode_query(reason: why, to: path)

  defp turn_away(socket, reason) do
    why = if reason == :too_many, do: "network", else: "site"

    attach_hook(socket, :place_refused, :handle_params, fn _params, url, socket ->
      {:halt, redirect(socket, to: full(why, path_of(url)))}
    end)
  end

  defp path_of(url) do
    %{path: at, query: query} = URI.parse(url)
    path(if query, do: "#{at}?#{query}", else: at)
  end

  # Keeps the gate told that the page is in use, and leaves it when asked to.
  defp follow(socket) do
    socket
    |> attach_hook(:place_used, :handle_event, fn _event, _params, socket ->
      RunGate.touch()
      {:cont, socket}
    end)
    |> attach_hook(:place_moved, :handle_params, fn _params, url, socket ->
      RunGate.touch()
      {:cont, assign(socket, :place_path, path_of(url))}
    end)
    |> attach_hook(:place_evicted, :handle_info, fn
      {RunGate, :evicted}, socket ->
        {:halt, redirect(socket, to: full("idle", socket.assigns.place_path))}

      _message, socket ->
        {:cont, socket}
    end)
  end
end
