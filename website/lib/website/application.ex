defmodule Demo.Application do
  # See https://hexdocs.pm/elixir/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    Website.GcSession.attach_telemetry()

    children =
      [
        DemoWeb.Telemetry,
        {DNSCluster, query: Application.get_env(:website, :dns_cluster_query) || :ignore},
        {Phoenix.PubSub, name: Demo.PubSub}
        # Start a worker by calling: Demo.Worker.start_link(arg)
        # {Demo.Worker, arg},
        # The memory page's sessions start before the endpoint serves them.
      ] ++
        Website.GcSession.children() ++
        [
          {Website.RunGate, Application.get_env(:website, :run_gate, [])},
          # Start to serve requests, typically the last entry
          DemoWeb.Endpoint
        ]

    # See https://hexdocs.pm/elixir/Supervisor.html
    # for other strategies and supported options
    opts = [strategy: :one_for_one, name: Demo.Supervisor]
    Supervisor.start_link(children, opts)
  end

  # Tell Phoenix to update the endpoint configuration
  # whenever the application is updated.
  @impl true
  def config_change(changed, _new, removed) do
    DemoWeb.Endpoint.config_change(changed, removed)
    :ok
  end
end
