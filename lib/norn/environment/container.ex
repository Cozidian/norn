defmodule Norn.Environment.Container do
  @moduledoc false
  @image "localhost/norn-worker:dev"

  def engine(value) when value in ["docker", :docker], do: {:ok, :docker}
  def engine(value) when value in ["podman", :podman], do: {:ok, :podman}
  def engine(_), do: {:error, :invalid_container_engine}

  defp options(root, name) do
    [
      "run",
      "--name",
      name,
      "--rm",
      "--pull=never",
      "--network=none",
      "--cap-drop=all",
      "--security-opt=no-new-privileges",
      "--read-only",
      "--pids-limit=256",
      "--memory=768m",
      "--volume",
      root <> ":/workspace:rw"
    ]
  end

  defp identity(:podman, _), do: {:ok, ["--userns=keep-id", "--http-proxy=false"]}

  defp identity(:docker, bin) do
    # Bind mounts are resolved on the daemon host. Never send a local
    # workspace path to an SSH or TCP context.
    args = ["context", "inspect", "--format", "{{.Endpoints.docker.Host}}"]

    with {"unix:///" <> _, 0} <- System.cmd(bin, args, stderr_to_stdout: true),
         {:ok, %{uid: uid, gid: gid}} <- File.stat("/proc/self") do
      # Preserve host file ownership and suppress Docker CLI proxy credentials.
      proxies = ~w(HTTP_PROXY HTTPS_PROXY ALL_PROXY FTP_PROXY NO_PROXY)
      empty = for key <- proxies, name <- [key, String.downcase(key)], do: "--env=#{name}="
      {:ok, ["--user=#{uid}:#{gid}" | empty]}
    else
      _ -> {:error, :local_docker_required}
    end
  end

  defp executable(engine, root) do
    cond do
      String.contains?(root, [":", "\n"]) -> {:error, :invalid_mount_path}
      bin = System.find_executable(Atom.to_string(engine)) -> {:ok, bin}
      engine == :docker -> {:error, :docker_not_installed}
      true -> {:error, :podman_not_installed}
    end
  end

  # A background shell gets the same mount and restrictions, but a separate
  # container. It cannot block or consume the workspace worker's protocol.
  def job(engine, root, command, id, timeout_ms) do
    with {:ok, bin} <- executable(engine, root),
         {:ok, identity} <- identity(engine, bin) do
      name = "norn-job-" <> id
      seconds = Integer.to_string(div(timeout_ms, 1000) + 3)
      # Backstop the supervisor's millisecond deadline if the client dies.
      shell =
        case engine do
          :podman -> ["--timeout", seconds, "--entrypoint=/bin/sh", @image]
          :docker -> ["--entrypoint=timeout", @image, "-k", "1", seconds, "/bin/sh"]
        end

      args = options(root, name) ++ identity ++ ["--stop-timeout=1"] ++ shell ++ ["-c", command]
      {:ok, [bin | args], name}
    end
  end

  # One attached container per environment. Only the workspace is mounted.
  def open(engine, root) do
    with {:ok, bin} <- executable(engine, root),
         {:ok, identity} <- identity(engine, bin) do
      name = "norn-worker-" <> Norn.Journal.id()
      args = options(root, name) ++ identity ++ ["-i", @image]

      port =
        Port.open({:spawn_executable, bin}, [
          :binary,
          :exit_status,
          {:env, Norn.Auth.scrub_env()},
          {:line, 2_000_000},
          {:args, args}
        ])

      case receive_reply(port) do
        %{"ready" => true} ->
          {:ok, port, name}

        _ ->
          close(port)
          {:error, if(engine == :docker, do: :docker_start_failed, else: :podman_start_failed)}
      end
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
