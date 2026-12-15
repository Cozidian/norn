defmodule Norn.MixProject do
  use Mix.Project

  def project do
    [
      app: :norn,
      version: "0.11.0",
      elixir: "~> 1.20",
      start_permanent: Mix.env() == :prod,
      deps: []
    ] ++ build(Mix.env())
  end

  defp build(:core) do
    [
      elixirc_paths: ["lib"],
      test_load_filters: [~r"^test/(?!presentation/).*_test\.exs$"],
      test_ignore_filters: [~r"^test/presentation/"]
    ]
  end

  defp build(_) do
    [elixirc_paths: ["lib", "presentation"], escript: [main_module: Norn.CLI]]
  end

  def application do
    [extra_applications: [:logger, :crypto, :ssl, :inets], mod: {Norn.Application, []}]
  end
end
