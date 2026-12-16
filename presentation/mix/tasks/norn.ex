defmodule Mix.Tasks.Norn do
  use Mix.Task
  @shortdoc "Run Norn sessions or manage model providers"
  @impl true
  def run(args) do
    Mix.Task.run("app.start")

    case Norn.CLI.execute(args) do
      :ok -> :ok
      {:error, reason} -> Mix.raise(Norn.ProviderCLI.error(reason))
    end
  end
end
