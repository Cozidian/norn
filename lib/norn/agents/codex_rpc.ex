defmodule Norn.Agents.CodexRPC do
  @moduledoc false
  # The port belongs to the calling process. Session cancellation also closes
  # the child's stdin, including when that caller is killed during a tool.
  def connect(opts, fun) do
    with {:ok, cmd, args, dir} <- command(opts),
         cwd = Path.join(dir, "empty"),
         :ok <- File.mkdir_p(cwd) do
      env = [
        {~c"CODEX_HOME", to_charlist(dir)},
        {~c"CODEX_API_KEY", false},
        {~c"CODEX_ACCESS_TOKEN", false} | Norn.Auth.scrub_env()
      ]

      port =
        Port.open({:spawn_executable, cmd}, [
          :binary,
          :exit_status,
          {:line, 8_388_608},
          args: args,
          cd: cwd,
          env: env
        ])

      client = %{port: port, deadline: now() + Keyword.get(opts, :timeout, 300_000)}

      try do
        request(client, "initialize", %{
          clientInfo: %{name: "norn", version: "0.2.0"},
          capabilities: %{experimentalApi: true}
        })

        write(client, %{method: "initialized"})
        fun.(client)
      catch
        {:codex, reason} -> {:error, reason}
      after
        if Port.info(port), do: Port.close(port)
      end
    end
  rescue
    _ in [ArgumentError, ErlangError] -> {:error, :codex_unavailable}
  end

  defp command(opts) do
    case opts[:command] do
      {cmd, args, dir} ->
        {:ok, cmd, args, dir}

      nil ->
        dir = Path.join(:filename.basedir(:user_data, "norn"), "codex")

        with cmd when is_binary(cmd) <- System.find_executable("codex"),
             :ok <- File.mkdir_p(dir),
             :ok <- File.chmod(dir, 0o700) do
          {:ok, cmd, ["app-server", "--stdio"], dir}
        else
          nil -> {:error, :codex_not_installed}
          error -> error
        end
    end
  end

  def request(client, method, params) do
    id = System.unique_integer([:positive, :monotonic])
    write(client, %{method: method, id: id, params: params})
    await(client, id, method)
  end

  defp await(client, id, method) do
    case read(client) do
      %{"id" => ^id, "result" => result} ->
        result

      %{"id" => ^id, "error" => error} ->
        fail({:codex_rpc, method, error["code"]})

      other ->
        decline(client, other)
        await(client, id, method)
    end
  end

  def decline(client, %{"id" => id, "method" => _}) do
    write(client, %{id: id, error: %{code: -32601, message: "Unsupported by Norn"}})
  end

  def decline(_, _), do: :ok

  def write(%{port: port}, data), do: Port.command(port, [JSON.encode!(data), "\n"])

  def read(%{port: port, deadline: deadline}) do
    remaining = deadline - now()
    if remaining <= 0, do: fail(:codex_timeout)

    receive do
      {^port, {:data, {:eol, line}}} ->
        case JSON.decode(line) do
          {:ok, %{} = msg} -> msg
          _ -> fail(:invalid_codex_response)
        end

      {^port, {:data, {:noeol, _}}} ->
        fail(:codex_frame_too_large)

      {^port, {:exit_status, _}} ->
        fail(:codex_disconnected)
    after
      remaining -> fail(:codex_timeout)
    end
  end

  def fail(reason), do: throw({:codex, reason})
  defp now, do: System.monotonic_time(:millisecond)
end
