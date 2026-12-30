defmodule DemoWeb.PageController do
  use DemoWeb, :controller

  alias Website.Benchmarks
  alias Website.ClientInput
  alias Website.LuaSandbox

  def home(conn, _params) do
    %{source: fib_source} = hd(LuaSandbox.home_snippets())

    render(conn, :home,
      fib_source: fib_source,
      fib_bytecode: compile_bytecode(fib_source),
      lua_version: LuaSandbox.lua_version()
    )
  end

  def about(conn, _params) do
    render(conn, :about, page_title: "About")
  end

  # Built once, when this module is compiled: no request asks the library anything.
  # Highlighted here, when the page is compiled, and not on each request.
  @stdlib (for module <- Website.Stdlib.build() do
             entries =
               for entry <- module.entries do
                 html =
                   entry.example &&
                     DemoWeb.Highlight.to_html(String.trim_trailing(entry.example), :lua)

                 Map.put(entry, :highlighted, html)
               end

             %{module | entries: entries}
           end)

  # The page's own part of the document, rendered once: it is large, and the
  # same for everyone. What differs per request, the token Run sends among it,
  # is in the layout.
  @stdlib_body %{modules: @stdlib, __changed__: nil}
               |> DemoWeb.StdlibBody.body()
               |> Phoenix.HTML.Safe.to_iodata()
               |> IO.iodata_to_binary()

  # The examples that can be run, and the state each one runs in.
  @example_profiles for module <- @stdlib,
                        %{run: profile} = entry <- module.entries,
                        profile != nil,
                        into: %{},
                        do: {entry.name, profile}

  def stdlib(conn, _params) do
    render(conn, :stdlib, page_title: "Standard library", body: @stdlib_body)
  end

  @doc """
  Runs an example of the reference page, or a visitor's edit of it, the way
  the Playground runs a script.
  """
  def run_example(conn, %{"name" => name, "source" => source})
      when is_map_key(@example_profiles, name) and is_binary(source) do
    if ClientInput.source_too_long?(source) do
      json(conn, %{status: "error", output: "", returns: [], error: too_long()})
    else
      result =
        LuaSandbox.run(source, get_session(conn, "visitor"),
          profile: @example_profiles[name],
          timeout_ms: LuaSandbox.page_timeout_ms(),
          bytecode: false
        )

      json(conn, %{
        status: result.status,
        output: String.replace_invalid(result.output),
        returns: Enum.map(result.returns, &String.replace_invalid/1),
        error: result.error && String.replace_invalid(result.error)
      })
    end
  end

  def run_example(conn, _params), do: send_resp(conn, 400, "")

  defp too_long, do: "The source is over #{ClientInput.max_source_bytes()} bytes."

  def benchmarks(conn, _params) do
    render(conn, :benchmarks,
      page_title: "Benchmarks",
      versions: Benchmarks.versions(),
      latest: Benchmarks.latest(),
      rows: Benchmarks.rows(),
      chart_rows: Benchmarks.chart_rows(),
      headline: Benchmarks.headline(),
      report: Benchmarks.report(),
      report_date: Benchmarks.report_date()
    )
  end

  # Where a page goes that there was no place for. It holds nothing open.
  def full(conn, params) do
    reason = if params["reason"] == "idle", do: :idle, else: :full
    back = DemoWeb.PagePlace.path(params["to"])

    if reason == :idle and Website.RunGate.room?() do
      redirect(conn, to: back)
    else
      html(conn, DemoWeb.Plugs.Places.page(reason, back))
    end
  end

  def health(conn, _params) do
    send_resp(conn, 200, "ok")
  end

  defp compile_bytecode(source) do
    case LuaSandbox.compile(source) do
      {:ok, _chunk, blocks} -> blocks
      {:error, _} -> []
    end
  end
end
