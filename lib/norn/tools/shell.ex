defmodule Norn.Tools.Shell do
  @moduledoc """
  Explicitly grant shell access inside a container environment. A command has
  access to the whole mounted workspace, including uncommitted changes.
  """
  @behaviour Norn.Tool

  @impl true
  def tools do
    [
      %{
        name: "run_command",
        description:
          "Run a shell command in the container workspace. Prefer simple inspections and new files separately from scripts requiring approval. Limit 15s, first 64 KiB.",
        fields: %{"command" => "Command for /bin/sh"}
      }
    ]
  end

  @impl true
  def call(_, _, nil), do: {:error, :no_environment}

  def call(name, args, env) do
    case Norn.Environment.info(env) do
      %{backend: backend} when backend in [:podman, :docker] ->
        Norn.Environment.execute(env, name, args)

      _ ->
        {:error, :podman_required}
    end
  end
end
