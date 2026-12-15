defmodule Norn.Tools.Program do
  @moduledoc false
  alias Norn.Workspace

  # Only the last component can be an alias. Bind to the checked target
  # so a subsequent change to the alias cannot redirect the read.
  def plan("/" <> _ = path, roots) when is_list(roots) do
    with true <- granted?(path, roots),
         {:ok, _} <- Workspace.resolve("/", Path.relative_to(Path.dirname(path), "/")),
         {:ok, target} <- resolve(path),
         true <- granted?(target, roots),
         :ok <- check(target) do
      {:program, target}
    else
      _ -> nil
    end
  end

  def plan(_, _), do: nil

  def read(target) do
    with :ok <- check(target) do
      Workspace.execute("/", "read_file", %{"path" => Path.relative_to(target, "/")})
    end
  end

  defp granted?(path, roots) do
    String.valid?(path) and not String.contains?(path, <<0>>) and
      not Workspace.credential_path?(path) and
      not Enum.any?(Path.split(path), &String.starts_with?(&1, ".")) and
      Enum.any?(roots, &String.starts_with?(path, &1 <> "/"))
  end

  defp resolve(path) do
    case File.lstat(path) do
      {:ok, %{type: :regular}} ->
        {:ok, path}

      {:ok, %{type: :symlink}} ->
        with {:ok, dest} <- File.read_link(path),
             true <- String.valid?(dest) and not String.starts_with?(dest, "~") do
          {:ok, Path.expand(dest, Path.dirname(path))}
        end

      _ ->
        nil
    end
  end

  defp check(target) do
    # Others must have read and execute. Neither group nor others can write.
    with {:ok, file} <- Workspace.resolve("/", Path.relative_to(target, "/")),
         {:ok, %{type: :regular, size: size, mode: mode}} <- File.lstat(file),
         true <- size <= 256 * 1024 and Bitwise.band(mode, 0o027) == 0o005 do
      :ok
    else
      _ -> {:error, :unavailable_program}
    end
  end
end
