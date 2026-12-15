defmodule Norn.Tools.OutputDirectory do
  @moduledoc false
  alias Norn.{Access, Approval, Tools, Workspace}

  # Separate from workspace mkdir. Outside the workspace, only an entire
  # single literal request can enter model review. No host shell fallback.
  def plan([{:start, ["mkdir", "-p", path]}], ctx), do: bind(path, true, ctx)
  def plan([{:start, ["mkdir", path]}], ctx), do: bind(path, false, ctx)
  def plan(_, _), do: nil

  defp bind({:home, suffix}, parents, ctx),
    do: bind(System.user_home!() <> "/" <> suffix, parents, ctx)

  defp bind("/" <> _ = path, parents, %{config: %{mode: "agent"} = config, info: info}) do
    with {Tools.Write, _} <- config.catalog["create_file"],
         :auto <- Access.action(config, "create_file"),
         false <- ".." in Path.split(path),
         absolute = Path.expand(path),
         false <- absolute == info.root or String.starts_with?(absolute, info.root <> "/"),
         roots when is_list(roots) <- get_in(config, [:inspection, "directory_roots"]),
         root when is_binary(root) <- Enum.find(roots, &String.starts_with?(absolute, &1 <> "/")),
         true <- Approval.ordinary?(Path.relative_to(absolute, "/")),
         relative = Path.relative_to(absolute, root),
         :ok <- check(root, relative) do
      {:output_directory, {root, relative}, parents}
    else
      _ -> nil
    end
  end

  defp bind(_, _, _), do: nil

  defp check(root, relative) do
    with {:ok, _} <- Workspace.resolve("/", Path.relative_to(root, "/")),
         {:ok, %{type: :directory}} <- File.lstat(root),
         {:ok, _} <- Workspace.resolve(root, relative) do
      :ok
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_path}
    end
  end

  def execute({:output_directory, {root, relative}, parents}) do
    with :ok <- check(root, relative),
         {:ok, _} <- Workspace.execute(root, "mkdir", %{"path" => relative, "parents" => parents}) do
      {:ok, "Directory ready · #{Path.join(root, relative)}\nexit status 0"}
    end
  end
end
