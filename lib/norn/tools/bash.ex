defmodule Norn.Tools.Bash do
  @moduledoc "Host shell. Only literal inspection probes qualify for automatic handling."
  @behaviour Norn.Tool
  @impl true
  def tools,
    do: [
      %{
        name: "bash",
        description:
          "Bash in the host workspace. Prefer workspace and skill tools. Auto supports literal workspace inspections, mkdir, touch, cp, and echo, printf or quoted heredocs to new files. Keep host scripts and external paths separate for review. Timeout 15s, output 64 KiB.",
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
