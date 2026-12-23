defmodule DemoWeb.CollectGarbage do
  @moduledoc """
  Collects a page's process, and its socket's, after each render.

  Rendering a bytecode listing leaves several megabytes of garbage on both
  heaps, and either process may then sit idle, holding it, for as long as the
  page is open. What the page really keeps is a small fraction of that.
  """

  import Phoenix.LiveView

  # Long enough for the socket to have written the render out.
  @after_ms 100

  def on_mount(:default, _params, _session, socket) do
    if connected?(socket) do
      {:cont,
       socket
       |> attach_hook(:collect_garbage, :after_render, &ask/1)
       |> attach_hook(:collect_garbage, :handle_info, &collect/2)}
    else
      {:cont, socket}
    end
  end

  defp ask(socket) do
    Process.send_after(self(), __MODULE__, @after_ms)
    socket
  end

  defp collect(__MODULE__, socket) do
    :erlang.garbage_collect()
    :erlang.garbage_collect(socket.transport_pid)
    {:halt, socket}
  end

  defp collect(_message, socket), do: {:cont, socket}
end
