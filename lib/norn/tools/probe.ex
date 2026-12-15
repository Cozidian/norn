defmodule Norn.Tools.Probe do
  @moduledoc """
  A small set of literal inspection requests answered without a shell.
  Bind the exact operation during planning. A failed probe never falls
  back to running the original command.
  """
  alias Norn.{Access, Environment, Tools}

  def plan(config, name, %{"command" => command})
      when is_binary(command) and is_pid(config.environment) do
    with true <- name in ["bash", "run_command"],
         {adapter, _} when adapter in [Tools.Bash, Tools.Shell] <- config.catalog[name],
         true <- adapter != Tools.Bash or Environment.info(config.environment).backend == :local,
         :auto <- Access.action(config, name),
         true <- Tools.Bash.valid?(command),
         true <- Regex.match?(~r/\A[a-zA-Z0-9_.\/ +\-]+\z/, command),
         {:ok, operation} <- parse(String.split(command, " ", trim: true), adapter, config) do
      {:probe, operation}
    else
      _ -> nil
    end
  end

  def plan(_, _, _), do: nil

  defp parse(["pwd"], _, _), do: {:ok, :pwd}
  defp parse(["ls"], _, config), do: file(config, "list_files", ".")
  defp parse(["ls", path], _, config), do: file(config, "list_files", path)
  defp parse(["cat", path], _, config), do: file(config, "read_file", path)

  defp parse(["command", "-v" | names], Tools.Bash, _) when length(names) in 1..32 do
    if Enum.all?(names, &Regex.match?(~r/\A[a-zA-Z0-9_][a-zA-Z0-9_.+\-]*\z/, &1)),
      do: {:ok, {:locate, names}}
  end

  defp parse(_, _, _), do: nil

  defp file(config, tool, path) do
    if match?({Tools.Read, _}, config.catalog[tool]) and
         Access.action(config, tool) in [:allow, :auto] and
         Path.type(path) == :relative and ".." not in Path.split(path) and
         not String.starts_with?(path, "-") do
      {:ok, {:file, tool, path}}
    end
  end

  def execute(env, operation) do
    info = Environment.info(env)

    with {:ok, output} <- inspect_operation(env, info, operation) do
      suffix = if info.backend == :podman, do: "\nexit status 0\n", else: "\nexit status 0"
      if byte_size(output) <= 65_536, do: {:ok, output <> suffix}, else: {:error, :too_large}
    end
  end

  defp inspect_operation(_, %{backend: :podman}, :pwd), do: {:ok, "/workspace\n"}
  defp inspect_operation(_, %{root: root}, :pwd), do: {:ok, root <> "\n"}

  defp inspect_operation(_, %{backend: :local}, {:locate, names}) do
    case Enum.flat_map(names, &List.wrap(System.find_executable(&1))) do
      [] -> {:error, "exit status 1\n"}
      paths -> {:ok, Enum.join(paths, "\n") <> "\n"}
    end
  end

  defp inspect_operation(env, _, {:file, "list_files", path}) do
    with {:ok, text} <- Environment.execute(env, "list_files", %{"path" => path}) do
      visible = String.split(text, "\n", trim: true) |> Enum.reject(&String.starts_with?(&1, "."))
      {:ok, Enum.map_join(visible, &(&1 <> "\n"))}
    end
  end

  defp inspect_operation(env, _, {:file, "read_file", path}),
    do: Environment.execute(env, "read_file", %{"path" => path})
end
