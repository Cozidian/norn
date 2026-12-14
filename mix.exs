defmodule Norn.MixProject do
  use Mix.Project

  def project do
    [
      app: :norn,
      version: "0.6.0",
      escript: [main_module: Norn.CLI],
      elixir: "~> 1.20",
      start_permanent: Mix.env() == :prod,
      deps: []
    ]
  end

  def application do
    [extra_applications: [:logger, :crypto, :ssl, :inets], mod: {Norn.Application, []}]
  end
end
