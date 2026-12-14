defmodule Norn.Environment.Podman do
  @moduledoc false
  @image "localhost/norn-worker:dev"

  defp options(root) do
    [
      "run",
      "--rm",
      "--pull=never",
      "--network=none",
      "--userns=keep-id",
      "--cap-drop=all",
      "--security-opt=no-new-privileges",
      "--read-only",
      "--pids-limit=256",
      "--memory=768m",
      "--volume",
      root <> ":/workspace:rw"
    ]
  end

  # A background shell gets the same mount and restrictions, but a separate
  # container. It cannot block or consume the workspace worker's protocol.
  def job(root, command, id, timeout_ms) do
    with podman when is_binary(podman) <- System.find_executable("podman"),
         false <- String.contains?(root, [":", "\n"]) do
      name = "norn-job-" <> id

      args =
        options(root) ++
          [
            "--name",
            name,
            "--timeout",
            Integer.to_string(div(timeout_ms, 1000) + 3),
            "--stop-timeout=1",
            "--entrypoint=/bin/sh",
            @image,
            "-c",
            command
          ]

      {:ok, [podman | args], name}
    else
      nil -> {:error, :podman_not_installed}
      true -> {:error, :invalid_mount_path}
    end
  end

  # One attached container per environment. Only the workspace is mounted.
  def open(root) do
    with podman when is_binary(podman) <- System.find_executable("podman"),
         false <- String.contains?(root, [":", "\n"]) do
      args = options(root) ++ ["-i", @image]

      port =
        Port.open({:spawn_executable, podman}, [
          :binary,
          :exit_status,
          {:env, Norn.Auth.scrub_env()},
          {:line, 2_000_000},
          {:args, args}
        ])

      case receive_reply(port) do
        %{"ready" => true} ->
          {:ok, port}

        _ ->
          close(port)
          {:error, :podman_start_failed}
      end
    else
      nil -> {:error, :podman_not_installed}
      true -> {:error, :invalid_mount_path}
    end
  end

  def execute(port, operation, args) do
    Port.command(port, [JSON.encode!([operation, args]), "\n"])

    case receive_reply(port) do
      %{"ok" => value} when is_binary(value) -> {:ok, value}
      %{"error" => reason} when is_binary(reason) -> {:error, reason}
      _ -> {:error, :worker_disconnected}
    end
  end

  def close(port) do
    if Port.info(port) do
      Port.command(port, "\"stop\"\n")

      receive do
        {^port, {:exit_status, _}} -> :ok
      after
        3_000 -> Port.close(port)
      end
    end
  rescue
    ArgumentError -> :ok
  end

  defp receive_reply(port) do
    receive do
      {^port, {:data, {:eol, data}}} ->
        case JSON.decode(data) do
          {:ok, value} -> value
          _ -> :invalid
        end

      {^port, _} ->
        :closed
    after
      25_000 -> :timeout
    end
  end
end
