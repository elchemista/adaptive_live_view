defmodule AdaptiveLiveView.MixProject do
  use Mix.Project

  def project do
    [
      app: :adaptive_live_view,
      version: "0.1.0",
      elixir: "~> 1.15",
      start_permanent: Mix.env() == :prod,
      deps: deps()
    ]
  end

  def application do
    [mod: {AdaptiveLiveView.Application, []}, extra_applications: [:logger]]
  end

  defp deps do
    [
      {:phoenix_live_view, "~> 1.1"},
      {:phoenix_pubsub, "~> 2.1"},
      {:telemetry, "~> 1.2"}
    ]
  end
end
