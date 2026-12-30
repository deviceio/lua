defmodule DemoWeb.Plugs.RunBodyLimit do
  @moduledoc """
  Refuses a body for the reference page's Run that is larger than it can need,
  before anything reads it.

  `DemoWeb.Plugs.BodyLimit` holds every request to one larger size. This holds
  Run to the size its route declares. An endpoint takes it the same way, with
  `@before_compile`, so that it runs ahead of the endpoint's plugs.
  """

  import Plug.Conn

  def call(%{path_info: [_, _, _] = path_info} = conn) do
    # The router decodes each segment before it matches, so this does too.
    with ["reference", "stdlib", "run"] <- Enum.map(path_info, &URI.decode/1),
         [length] <- get_req_header(conn, "content-length"),
         {bytes, ""} <- Integer.parse(length),
         true <- bytes > DemoWeb.Router.run_max_body_bytes() do
      conn |> send_resp(413, "") |> halt()
    else
      _ -> conn
    end
  end

  def call(conn), do: conn

  defmacro __before_compile__(_env) do
    quote do
      defoverridable call: 2

      def call(conn, opts) do
        case DemoWeb.Plugs.RunBodyLimit.call(conn) do
          %{halted: true} = conn -> conn
          conn -> super(conn, opts)
        end
      end
    end
  end
end
