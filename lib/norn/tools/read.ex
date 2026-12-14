defmodule Norn.Tools.Read do
  @moduledoc "List directories and read UTF-8 text within a workspace."
  @behaviour Norn.Tool

  @impl true
  def tools do
    [
      %{
        name: "list_files",
        description: "List up to 500 entries in a directory.",
        fields: %{"path" => "Relative directory name. Use . for the workspace root."}
      },
      %{
        name: "read_file",
        description: "Read a UTF-8 file of up to 256 KiB.",
        fields: %{"path" => "Relative file name"}
      }
    ]
  end

  @impl true
  def call(_, _, nil), do: {:error, :no_environment}
  def call(name, args, env), do: Norn.Environment.execute(env, name, args)
end
