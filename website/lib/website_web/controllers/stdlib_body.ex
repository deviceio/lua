defmodule DemoWeb.StdlibBody do
  @moduledoc """
  The standard library reference page, between the site's navigation and footer.

  `DemoWeb.PageController` renders it once, when it is compiled, so it may hold
  nothing that differs from one request to the next.
  """
  use Phoenix.Component

  import DemoWeb.CoreComponents, only: [icon: 1]

  alias Website.Stdlib

  embed_templates "stdlib_body/*"

  attr :mark, :atom, required: true

  def stdlib_mark(assigns) do
    ~H"""
    <span data-mark={@mark} class={["badge badge-sm badge-soft whitespace-nowrap", mark_color(@mark)]}>
      {Stdlib.mark_label(@mark)}
    </span>
    """
  end

  @doc "What an example's state has that `Lua.new/0` does not."
  def run_note(:files), do: "Runs here with an empty file system held in memory."

  defp mark_color(:not_available), do: "badge-error"
  defp mark_color(:sandboxed), do: "badge-warning"
  defp mark_color(:filesystem), do: "badge-info"
  defp mark_color(:differs), do: "badge-secondary"
  defp mark_color(:partial), do: "badge-accent"
end
