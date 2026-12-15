defmodule Norn.Workspace do
  @moduledoc false
  # This module also runs inside the container. Keep it independent of the host.
  @limit 256 * 1024

  # Keep this check in the worker as well as the host. Bulk searches must
  # skip likely credentials before reading or returning matching lines.
  @credentials ~w(.aws .ssh .gnupg .kube .docker .netrc .npmrc .pypirc .git-credentials
                  .env credentials secrets auth.json authorized_keys id_rsa id_ed25519
                  id_ecdsa id_dsa)
  def credential_path?(path) do
    path
    |> Path.split()
    |> Enum.any?(fn part ->
      name = String.downcase(part)

      name in @credentials or String.starts_with?(name, [".env.", "credentials.", "secrets."]) or
        Path.extname(name) in ~w(.key .pem .p12 .pfx)
    end)
  end

  def execute(root, "glob", %{"pattern" => pattern})
      when is_binary(pattern) and byte_size(pattern) in 1..256 do
    parts = Path.split(pattern)

    if Path.type(pattern) == :relative and ".." not in parts and length(parts) <= 32 do
      matchers =
        for part <- parts, part != "." do
          if part == "**" do
            :recursive
          else
            source =
              Regex.escape(part) |> String.replace("\\*", ".*") |> String.replace("\\?", ".")

            Regex.compile!("\\A" <> source <> "\\z", "us")
          end
        end

      hits = paths(root) |> Stream.filter(&matches?(Path.split(&1), matchers)) |> Enum.take(500)
      {:ok, Enum.join(Enum.sort(hits), "\n")}
    else
      {:error, :invalid_path}
    end
  end

  def execute(root, "list_files", %{"path" => path}) do
    with {:ok, dir} <- resolve(root, path),
         {:ok, entries} <- File.ls(dir) do
      names = entries |> Enum.filter(&String.valid?/1) |> Enum.sort() |> Enum.take(500)
      {:ok, Enum.join(names, "\n")}
    end
  end

  def execute(root, "read_file", %{"path" => path}), do: read(root, path)

  def execute(root, "mkdir", %{"path" => path, "parents" => parents}) do
    with {:ok, dir} <- resolve(root, path),
         :ok <- if(parents, do: File.mkdir_p(dir), else: File.mkdir(dir)) do
      {:ok, ""}
    end
  end

  def execute(root, "ls", %{"path" => path, "flags" => flags}) do
    with {:ok, file} <- resolve(root, path), {:ok, stat} <- File.lstat(file) do
      if stat.type == :directory and not String.contains?(flags, "d") do
        with {:ok, names} <- File.ls(file) do
          all = String.contains?(flags, ["a", "A"])

          output =
            names
            |> Enum.filter(&(String.valid?(&1) and (all or not String.starts_with?(&1, "."))))
            |> Enum.sort()
            |> Enum.take(500)
            |> Enum.map_join(&listing(file, &1, flags))

          {:ok, output}
        end
      else
        {:ok, listing(root, path, flags)}
      end
    end
  end

  def execute(root, "create_file", %{"path" => path, "content" => content})
      when is_binary(content) do
    with {:ok, file} <- resolve(root, path),
         :ok <- text(content),
         :ok <- File.mkdir_p(Path.dirname(file)),
         :ok <- File.write(file, content, [:exclusive]) do
      {:ok, "Created #{path}"}
    end
  end

  def execute(root, "apply_patch", %{"path" => path, "edits" => edits})
      when is_list(edits) and length(edits) in 1..64 do
    with {:ok, contents} <- read(root, path),
         {:ok, updated} <- revise(contents, edits),
         :ok <- patch(root, path, {:ok, contents}, updated) do
      {:ok, "Updated #{path}"}
    end
  end

  def execute(root, "replace_text", %{"path" => path, "old" => old, "new" => new})
      when is_binary(old) and old != "" and is_binary(new) do
    execute(root, "apply_patch", %{"path" => path, "edits" => [%{"old" => old, "new" => new}]})
  end

  def execute(root, "search", %{"text" => query}) when is_binary(query) and query != "" do
    hits =
      paths(root)
      |> Stream.take(5000)
      |> Stream.reject(&credential_path?/1)
      |> Stream.flat_map(fn path ->
        case read(root, path) do
          {:ok, text} ->
            text
            |> String.split("\n")
            |> Stream.with_index(1)
            |> Stream.filter(fn {line, _} -> String.contains?(line, query) end)
            |> Stream.map(fn {line, n} -> "#{path}:#{n}: " <> String.slice(line, 0, 240) end)

          _ ->
            []
        end
      end)
      |> Enum.take(100)

    {:ok, Enum.join(hits, "\n")}
  end

  def execute(root, "read_lines", %{"path" => path, "start" => start} = args)
      when is_integer(start) and start > 0 do
    with {:ok, text} <- read(root, path) do
      lines = String.split(text, "\n") |> Enum.slice(start - 1, min(200, args["count"] || 80))

      {:ok,
       Enum.with_index(lines, start) |> Enum.map_join("\n", fn {line, n} -> "#{n}  #{line}" end)}
    end
  end

  def execute(root, "diagnose", %{"path" => path}) do
    with {:ok, text} <- read(root, path) do
      result =
        case Path.extname(path) do
          ".json" ->
            JSON.decode(text)

          ext when ext in [".ex", ".exs"] ->
            Code.string_to_quoted(text, static_atoms_encoder: fn name, _ -> {:ok, name} end)

          _ ->
            {:error, :unsupported_format}
        end

      case result do
        {:ok, _} -> {:ok, "Syntax OK"}
        {:error, reason} -> {:error, inspect(reason, limit: 10)}
      end
    end
  end

  def execute(_, _, _), do: {:error, :invalid_operation}

  defp listing(dir, name, flags) do
    with true <- String.contains?(flags, "l"),
         {:ok, stat} <- File.lstat(Path.join(dir, name)) do
      mode = Integer.to_string(Bitwise.band(stat.mode, 0o777), 8)
      "#{stat.type} #{mode} #{stat.size} #{name}\n"
    else
      _ -> name <> "\n"
    end
  end

  # Advance a set of pattern positions. A recursive wildcard can skip a
  # component or consume it, without following links or expanding a host glob.
  defp matches?(parts, matchers) do
    positions =
      Enum.reduce(parts, [matchers], fn part, states ->
        states |> Enum.flat_map(&advance(&1, part)) |> Enum.uniq()
      end)

    Enum.any?(positions, &Enum.all?(&1, fn m -> m == :recursive end))
  end

  defp advance([], _), do: []
  defp advance([:recursive | rest] = all, part), do: [all | advance(rest, part)]
  defp advance([match | rest], part), do: if(Regex.match?(match, part), do: [rest], else: [])

  def revise(contents, edits) when is_list(edits) and length(edits) in 1..64,
    do: Enum.reduce_while(edits, {:ok, contents}, &edit/2)

  def revise(_, _), do: {:error, :invalid_operation}

  defp edit(%{"old" => old, "new" => new}, {:ok, current})
       when is_binary(old) and old != "" and is_binary(new) do
    case String.split(current, old, parts: 3) do
      [before, trailing] ->
        updated = before <> new <> trailing

        if byte_size(updated) <= @limit,
          do: {:cont, {:ok, updated}},
          else: {:halt, {:error, :too_large}}

      [_] ->
        {:halt, {:error, :text_not_found}}

      _ ->
        {:halt, {:error, :ambiguous_match}}
    end
  end

  defp edit(_, _), do: {:halt, {:error, :invalid_patch}}

  def paths(root, opts \\ []) do
    paths(root, "", Keyword.get(opts, :skip, []), Keyword.get(opts, :skip_hidden, false))
  end

  defp paths(root, relative, skip, skip_hidden) do
    case File.ls(Path.join(root, relative)) do
      {:ok, files} ->
        Stream.flat_map(files, fn file ->
          path = if relative == "", do: file, else: Path.join(relative, file)

          if file == ".git" or !String.valid?(file) or
               (skip_hidden and String.starts_with?(file, ".")) do
            []
          else
            case File.lstat(Path.join(root, path)) do
              {:ok, %{type: :regular}} ->
                [path]

              {:ok, %{type: :directory}} ->
                if file in skip, do: [], else: paths(root, path, skip, skip_hidden)

              _ ->
                []
            end
          end
        end)

      _ ->
        []
    end
  end

  def patch(root, path, :missing, new) do
    with {:ok, _} <- execute(root, "create_file", %{"path" => path, "content" => new}), do: :ok
  end

  def patch(root, path, {:ok, old}, new) do
    with {:ok, ^old} <- read(root, path),
         :ok <- text(new),
         {:ok, file} <- resolve(root, path) do
      replace(file, new)
    else
      {:ok, _} -> {:error, :conflict}
      err -> err
    end
  end

  # Available to an explicit client undo only. This is deliberately absent
  # from execute/3 and from every provider's tool catalog.
  def revert(root, path, expected, nil) do
    with {:ok, ^expected} <- read(root, path),
         {:ok, file} <- resolve(root, path) do
      File.rm(file)
    else
      _ -> {:error, :conflict}
    end
  end

  def revert(root, path, expected, previous) when is_binary(previous),
    do: patch(root, path, {:ok, expected}, previous)

  # Refuse symlink components even when the final path does not exist yet.
  # These checks protect against mistakes in trusted local directories, not
  # concurrent hostile modification of a directory by another OS process.
  def resolve(root, path) when is_binary(path) do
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

  def resolve(_, _), do: {:error, :invalid_path}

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
