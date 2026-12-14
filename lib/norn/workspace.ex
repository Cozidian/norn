defmodule Norn.Workspace do
  @moduledoc false
  # This module also runs inside the container. Keep it independent of the host.
  @limit 256 * 1024

  def execute(root, "list_files", %{"path" => path}) do
    with {:ok, dir} <- resolve(root, path),
         {:ok, entries} <- File.ls(dir) do
      names = entries |> Enum.filter(&String.valid?/1) |> Enum.sort() |> Enum.take(500)
      {:ok, Enum.join(names, "\n")}
    end
  end

  def execute(root, "read_file", %{"path" => path}), do: read(root, path)

  def execute(root, "create_file", %{"path" => path, "content" => content})
      when is_binary(content) do
    with {:ok, file} <- resolve(root, path),
         :ok <- text(content),
         :ok <- File.mkdir_p(Path.dirname(file)),
         :ok <- File.write(file, content, [:exclusive]) do
      {:ok, "Created #{path}"}
    end
  end

  def execute(root, "replace_text", %{"path" => path, "old" => old, "new" => new})
      when is_binary(old) and old != "" and is_binary(new) do
    with {:ok, contents} <- read(root, path),
         [before, trailing] <- String.split(contents, old, parts: 3),
         updated = before <> new <> trailing,
         :ok <- text(updated),
         {:ok, file} <- resolve(root, path),
         :ok <- replace(file, updated) do
      {:ok, "Updated #{path}"}
    else
      [_] -> {:error, :text_not_found}
      [_, _, _] -> {:error, :ambiguous_match}
      error -> error
    end
  end

  def execute(_, _, _), do: {:error, :invalid_operation}

  # Refuse symlink components even when the final path does not exist yet.
  # These checks protect against mistakes in trusted local directories, not
  # concurrent hostile modification of a directory by another OS process.
  defp resolve(root, path) when is_binary(path) do
    parts = Path.split(path)

    if path == "" or Path.type(path) != :relative or ".." in parts or
         String.contains?(path, <<0>>) do
      {:error, :invalid_path}
    else
      Enum.reduce_while(parts, {:ok, root}, fn part, {:ok, parent} ->
        next = Path.join(parent, part)

        case File.lstat(next) do
          {:ok, %{type: :symlink}} -> {:halt, {:error, :symlink}}
          {:ok, %{type: type}} when type in [:directory, :regular] -> {:cont, {:ok, next}}
          {:ok, _} -> {:halt, {:error, :special_file}}
          {:error, :enoent} -> {:cont, {:ok, next}}
          {:error, _} = error -> {:halt, error}
        end
      end)
    end
  end

  defp resolve(_, _), do: {:error, :invalid_path}

  defp read(root, path) do
    with {:ok, file} <- resolve(root, path),
         {:ok, %{type: :regular, size: size}} when size <= @limit <- File.lstat(file),
         {:ok, contents} <- File.read(file),
         :ok <- text(contents) do
      {:ok, contents}
    else
      {:ok, %{type: :regular}} -> {:error, :too_large}
      {:ok, _} -> {:error, :not_a_file}
      error -> error
    end
  end

  defp text(contents) do
    cond do
      byte_size(contents) > @limit -> {:error, :too_large}
      not String.valid?(contents) or String.contains?(contents, <<0>>) -> {:error, :not_text}
      true -> :ok
    end
  end

  defp replace(file, contents) do
    tmp = file <> ".norn-" <> Base.url_encode64(:crypto.strong_rand_bytes(8), padding: false)

    with {:ok, %{mode: mode}} <- File.stat(file),
         :ok <- File.write(tmp, contents, [:exclusive]) do
      try do
        with :ok <- File.chmod(tmp, Bitwise.band(mode, 0o777)), do: File.rename(tmp, file)
      after
        File.rm(tmp)
      end
    end
  end
end
