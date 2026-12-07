defmodule AdaptiveLiveView.MixProject do
  use Mix.Project

  @version "0.1.0"

  def project do
    [
      app: :adaptive_live_view,
      version: @version,
      elixir: "~> 1.15",
      description:
        "Keeps Phoenix LiveView pages usable under node pressure by journaling deferrable actions in the browser.",
      start_permanent: Mix.env() == :prod,
      elixirc_paths: elixirc_paths(Mix.env()),
      deps: deps(),
      package: package(),
      docs: [main: "readme", extras: ["README.md"], source_ref: "v#{@version}"]
    ]
  end

  def application do
    [mod: {AdaptiveLiveView.Application, []}, extra_applications: [:logger]]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_env), do: ["lib"]

  defp deps do
    [
      {:phoenix, "~> 1.7"},
      {:phoenix_live_view, "~> 1.1"},
      {:phoenix_pubsub, "~> 2.1"},
      {:telemetry, "~> 1.2"}
    ]
  end

  # Add `licenses` and `links` before publishing to Hex.
  defp package do
    [
      files:
        ~w(lib priv/static/adaptive_live_view.js priv/static/package.json package.json mix.exs README.md .formatter.exs)
    ]
  end
end
