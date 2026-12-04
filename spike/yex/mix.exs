defmodule YexSpike.MixProject do
  use Mix.Project

  def project do
    [
      app: :yex_spike,
      version: "0.0.1",
      elixir: "~> 1.18",
      start_permanent: false,
      deps: deps()
    ]
  end

  def application do
    [extra_applications: [:logger, :runtime_tools], mod: {YexSpike.Application, []}]
  end

  defp deps do
    [
      {:y_ex, "~> 0.14.0"},
      {:phoenix, "~> 1.8"},
      {:bandit, "~> 1.6"},
      {:jason, "~> 1.4"},
      {:postgrex, "~> 0.20"}
    ]
  end
end
