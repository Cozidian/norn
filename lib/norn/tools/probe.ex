defmodule Norn.Tools.Probe do
  @moduledoc "Execute a prechecked literal command sequence without starting a shell."
  alias Norn.{Edits, Environment, Skills}

  def execute(config, operations) do
    info = Environment.info(config.environment)

    case run(operations, config, info, :ok, "") do
      {:ok, output} ->
        suffix = if info.backend == :podman, do: "\nexit status 0\n", else: "\nexit status 0"
        {:ok, output <> suffix}

      error ->
        error
    end
  end

  defp run([], _, _, :ok, output), do: {:ok, output}

  defp run([], _, _, {:error, {:inspection, _}}, output),
    do: {:error, String.trim_trailing(output)}

  defp run([], _, _, error, _), do: error

  defp run([{op, action} | rest], config, info, status, output) do
    if (op == "&&" and status != :ok) or (op == "||" and status == :ok) do
      run(rest, config, info, status, output)
    else
      case perform(action, config, info) do
        {:ok, text} when byte_size(text) + byte_size(output) <= 65_536 ->
          run(rest, config, info, :ok, output <> text)

        {:ok, _} ->
          {:error, :too_large}

        {:error, {:inspection, text}} = error
        when byte_size(text) + byte_size(output) <= 65_536 ->
          run(rest, config, info, error, output <> text)

        {:error, {:inspection, _}} ->
          {:error, :too_large}

        {:error, reason} = error ->
          run(rest, config, info, error, output <> Norn.Protocol.error(reason) <> "\n")
      end
    end
  end

  defp perform(:pwd, _, %{backend: :podman}), do: {:ok, "/workspace\n"}
  defp perform(:pwd, _, %{root: root}), do: {:ok, root <> "\n"}
  defp perform({:text, text}, _, _), do: {:ok, text}

  defp perform({:filter, source, op}, config, info) do
    with {:ok, text} <- perform(source, config, info), do: {:ok, format(text, op)}
  end

  defp perform({:metadata, paths, flags}, _, _),
    do: Norn.Tools.Inspection.metadata(paths, flags)

  defp perform({:git_status, flags}, config, _) do
    case Environment.execute(config.environment, :sandbox, {:git_status, flags}) do
      {:error, reason} -> {:error, {:inspection, Norn.Protocol.error(reason) <> "\n"}}
      ok -> ok
    end
  end

  defp perform({:batch, actions}, config, info),
    do: run(Enum.map(actions, &{"&&", &1}), config, info, :ok, "")

  defp perform({:glob, name}, config, _) do
    with {:ok, files} <- Environment.execute(config.environment, "glob", %{"pattern" => "**/*"}) do
      prefix = if name == "find", do: "./", else: ""
      {:ok, Enum.map_join(String.split(files, "\n", trim: true), &(prefix <> &1 <> "\n"))}
    end
  end

  defp perform({:locate, names}, _, %{backend: :local}) do
    case Enum.flat_map(names, &List.wrap(System.find_executable(&1))) do
      [] -> {:error, "exit status 1\n"}
      paths -> {:ok, Enum.join(paths, "\n") <> "\n"}
    end
  end

  defp perform({:list, paths, flags}, config, _) do
    Enum.reduce_while(paths, {:ok, ""}, fn path, {:ok, acc} ->
      case Environment.execute(config.environment, "ls", %{"path" => path, "flags" => flags}) do
        {:ok, lines} when byte_size(acc) + byte_size(lines) <= 65_536 ->
          {:cont, {:ok, acc <> lines}}

        {:ok, _} ->
          {:halt, {:error, :too_large}}

        error ->
          {:halt, error}
      end
    end)
  end

  defp perform({:mkdir, path, parents}, config, _),
    do: Environment.execute(config.environment, "mkdir", %{"path" => path, "parents" => parents})

  defp perform({:create, path, src}, config, _) do
    with {:ok, text} <- read(config.environment, src),
         args = %{"path" => path, "content" => text},
         plan = Edits.prepare(config, "create_file", args),
         {:ok, _} <- Edits.execute(plan, config, "create_file", args) do
      {:ok, ""}
    end
  end

  defp perform({:read, source, {:grep, pattern}}, config, _) do
    with {:ok, text} <- read(config.environment, source) do
      lines = text |> String.split("\n") |> Enum.with_index(1)
      hits = for {line, n} <- lines, String.contains?(line, pattern), do: "#{n}:#{line}\n"
      if hits == [], do: {:error, "exit status 1\n"}, else: {:ok, Enum.join(hits)}
    end
  end

  defp perform({:read, source, format}, config, _) do
    with {:ok, text} <- read(config.environment, source), do: {:ok, format(text, format)}
  end

  defp read(_, {:text, text}), do: {:ok, text}
  defp read(_, {:skill, skill, path}), do: Skills.resource(skill, path)
  defp read(env, {:file, path}), do: Environment.execute(env, "read_file", %{"path" => path})

  defp format(text, :cat), do: text

  defp format(text, {:count, flag, path}) do
    count =
      case flag do
        "-c" -> byte_size(text)
        "-l" -> length(:binary.matches(text, "\n"))
        "-w" -> length(String.split(text))
      end

    if path, do: "#{count} #{path}\n", else: "#{count}\n"
  end

  defp format(text, op) do
    lines = String.split(text, ~r/(?<=\n)/, trim: true)

    case op do
      {"head", n} -> Enum.take(lines, n)
      {"tail", n} -> Enum.take(lines, -n)
      {:lines, first, last} -> Enum.slice(lines, first - 1, max(1, last - first + 1))
    end
    |> Enum.join()
  end
end
