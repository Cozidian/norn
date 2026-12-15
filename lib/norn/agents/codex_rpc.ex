defmodule Norn.Agents.CodexRPC do
  @moduledoc false

  # A profile preference, never a token, account identifier or home path.
  # Only read-only account checks and agent operations can inherit CODEX_HOME.
  def profile(opts \\ []) do
    if File.regular?(marker(opts)), do: :cli, else: :dedicated
  end

  def select(opts, :cli) do
    case File.write(marker(opts), "", [:exclusive]) do
      {:error, :eexist} -> if profile(opts) == :cli, do: :ok, else: {:error, :invalid_profile}
      result -> result
    end
  end

  def select(opts, :dedicated) do
    case File.rm(marker(opts)) do
      {:error, :enoent} -> :ok
      result -> result
    end
  end

  defp marker(opts), do: Path.join(home(opts), "norn-use-cli")

  defp home(opts) do
    case opts[:command] do
      {_, _, dir} -> dir
      nil -> Path.join(:filename.basedir(:user_data, "norn"), "codex")
    end
  end

  # The port belongs to the calling process. Session cancellation also closes
  # the child's stdin, including when that caller is killed during a tool.
  def connect(opts, fun) do
    with {:ok, cmd, args, dir} <- command(opts),
         cwd = Path.join(dir, "empty"),
         :ok <- File.mkdir_p(cwd) do
      env = Norn.Auth.scrub_env()

      env =
        case opts[:profile] || profile(opts) do
          :dedicated -> [{~c"CODEX_HOME", to_charlist(dir)} | env]
          :cli -> env
        end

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
          clientInfo: %{name: "norn", version: to_string(Application.spec(:norn, :vsn))},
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
        dir = home(opts)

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
    id = dispatch(client, method, params)
    await(client, id, method)
  end

  def dispatch(client, method, params) do
    id = System.unique_integer([:positive, :monotonic])
    write(client, %{method: method, id: id, params: params})
    id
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

  def read(%{port: port, deadline: deadline}, steering? \\ false) do
    remaining = if deadline == :session, do: :infinity, else: deadline - now()
    if is_integer(remaining) and remaining <= 0, do: fail(:codex_timeout)

    receive do
      :norn_steer when steering? ->
        :norn_steer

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
