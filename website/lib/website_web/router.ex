defmodule DemoWeb.Router do
  use DemoWeb, :router

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash
    plug :put_root_layout, html: {DemoWeb.Layouts, :root}
    plug :protect_from_forgery
    plug :put_secure_browser_headers
    plug DemoWeb.Plugs.Visitor
  end

  # The mailbox preview posts a form. It exists in development only.
  pipeline :dev_forms do
    plug Plug.Parsers, parsers: [:urlencoded]
  end

  pipeline :api do
    plug :accepts, ["json"]
  end

  # Run sends a name and a source. A browser writes a byte of the source as six
  # at most (`\u0001`), and sends no more than one character over the source
  # limit, so that the server can say it is too long. The rest is the name and
  # the JSON around them.
  @run_max_body_bytes 6 * (Website.ClientInput.max_source_bytes() + 1) + 200

  @doc "The largest body of a request to run an example of the reference page."
  def run_max_body_bytes, do: @run_max_body_bytes

  # The reference page's Run button. It is called by the page's own script, with
  # the page's session and token.
  pipeline :example_run do
    plug :accepts, ["json"]
    plug :fetch_session

    # The route reads its own body, ahead of the token check, which looks among
    # the parsed parameters.
    plug Plug.Parsers,
      parsers: [:json],
      body_reader: {DemoWeb.Plugs.BodyLimit, :read_stored_body, []},
      json_decoder: Phoenix.json_library(),
      length: @run_max_body_bytes

    plug :protect_from_forgery
    plug :put_secure_browser_headers
    plug DemoWeb.Plugs.Visitor
  end

  scope "/", DemoWeb do
    get "/health", PageController, :health
    get "/full", PageController, :full
  end

  scope "/", DemoWeb do
    pipe_through :browser

    get "/", PageController, :home
    get "/about", PageController, :about
    get "/benchmarks", PageController, :benchmarks
    live "/memory", MemoryLive
    live "/memory/:example", MemoryLive
    live "/playground", PlaygroundLive, :index
    live "/playground/:example", PlaygroundLive, :example
    live "/tour", TourLive, :index
    live "/tour/:slug", TourLive, :lesson
    live "/reference/opcodes", OpcodesLive, :index
    get "/reference/stdlib", PageController, :stdlib
  end

  scope "/", DemoWeb do
    pipe_through :example_run

    post "/reference/stdlib/run", PageController, :run_example,
      metadata: %{max_body_bytes: @run_max_body_bytes}
  end

  # Other scopes may use custom stacks.
  # scope "/api", DemoWeb do
  #   pipe_through :api
  # end

  # Enable LiveDashboard and Swoosh mailbox preview in development
  if Application.compile_env(:website, :dev_routes) do
    # If you want to use the LiveDashboard in production, you should put
    # it behind authentication and allow only admins to access it.
    # If your application does not have an admins-only section yet,
    # you can use Plug.BasicAuth to set up some basic authentication
    # as long as you are also using SSL (which you should anyway).
    import Phoenix.LiveDashboard.Router

    scope "/dev" do
      pipe_through [:dev_forms, :browser]

      live_dashboard "/dashboard", metrics: DemoWeb.Telemetry
      forward "/mailbox", Plug.Swoosh.MailboxPreview
    end
  end
end
