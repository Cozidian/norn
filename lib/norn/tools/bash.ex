defmodule Norn.Tools.Bash do
  @moduledoc "Host shell. Norn.Access requires a fresh approval for each command."
  @behaviour Norn.Tool
  @impl true
  def tools,
    do: [
      %{
        name: "bash",
        description:
          "Propose Bash on the host, starting in the workspace. Each command requires explicit approval. Timeout 15s, output 64 KiB.",
        fields: %{"command" => "Exact Bash command for review"}
      }
    ]

  @impl true
  def call("bash", args, env) when is_pid(env), do: Norn.Environment.execute(env, "bash", args)
  def call(_, _, _), do: {:error, :workspace_required}

  def valid?(command) do
    is_binary(command) and byte_size(command) in 1..16_384 and String.valid?(command) and
      String.trim(command) != "" and not String.contains?(command, <<0>>)
  end

  def execute(root, %{"command" => command}) do
    with true <- valid?(command),
         timeout when is_binary(timeout) <- System.find_executable("timeout"),
         bash when is_binary(bash) <- System.find_executable("bash") do
      Norn.Tools.Host.run(timeout, bash, ["--noprofile", "--norc", "-c", command], root)
    else
      false -> {:error, :invalid_command}
      nil -> {:error, :bash_or_timeout_missing}
    end
  end
end
