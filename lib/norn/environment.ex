defmodule Norn.Environment do
  @moduledoc """
  A single owner for operations on a workspace. Sharing the process shares files
  and serializes tool operations. Closing it ends every attached session.
  """
  use GenServer, restart: :temporary
  alias Norn.Environment.Podman

  def start_link({root, backend}) do
    name = {:via, Registry, {Norn.Registry, {:environment, root}}}
    GenServer.start_link(__MODULE__, {root, backend}, name: name, timeout: 32_000)
  end

  def open(path, backend) when is_binary(path) and backend in [:local, :podman] do
    root = Path.expand(path)

    with :ok <- directory(root) do
      DynamicSupervisor.start_child(Norn.Environments, {__MODULE__, {root, backend}})
    end
  end

  def open(_, _), do: {:error, :invalid_environment}

  def info(pid), do: GenServer.call(pid, :info, :infinity)

  def execute(pid, operation, args),
    do: GenServer.call(pid, {:execute, operation, args}, :infinity)

  def snapshot(pid, path), do: GenServer.call(pid, {:snapshot, Path.expand(path)}, :infinity)
  def close(pid), do: GenServer.stop(pid)

  @impl true
  def init({root, backend}) do
    result = if backend == :podman, do: Podman.open(root), else: {:ok, nil}

    case result do
      {:ok, port} -> {:ok, %{root: root, backend: backend, port: port}}
      {:error, reason} -> {:stop, reason}
    end
  end

  @impl true
  def handle_call(:info, _from, state), do: {:reply, Map.take(state, [:root, :backend]), state}

  def handle_call({:snapshot, destination}, _from, state) do
    {:reply, copy_workspace(state.root, destination), state}
  end

  def handle_call({:execute, operation, args}, _from, state) do
    result =
      case state.backend do
        :local -> Norn.Workspace.execute(state.root, operation, args)
        :podman -> Podman.execute(state.port, operation, args)
      end

    case result do
      {:error, :worker_disconnected} -> {:stop, :normal, result, state}
      _ -> {:reply, result, state}
    end
  end

  @impl true
  def handle_info({port, {:exit_status, _}}, %{port: port} = state), do: {:stop, :normal, state}

  @impl true
  def terminate(_reason, %{port: port}) when is_port(port), do: Podman.close(port)
  def terminate(_, _), do: :ok

  # Reject aliases, both for the one-owner rule and to prevent a recursive
  # snapshot through a symlink leading back into the source directory.
  defp directory(path) do
    parent = Path.dirname(path)

    with :ok <- if(parent == path, do: :ok, else: directory(parent)) do
      case File.lstat(path) do
        {:ok, %{type: :directory}} -> :ok
        {:ok, %{type: :symlink}} -> {:error, :symlink}
        {:ok, _} -> {:error, :enotdir}
        error -> error
      end
    end
  end

  defp copy_workspace(root, destination) do
    with :ok <- directory(Path.dirname(destination)),
         false <- List.starts_with?(Path.split(destination), Path.split(root)),
         :ok <- File.mkdir(destination) do
      try do
        File.chmod!(destination, 0o700)
        copy_tree(root, destination)
        :ok
      rescue
        e in File.Error -> {:error, {:snapshot_failed, e.reason}}
        e in File.CopyError -> {:error, {:snapshot_failed, e.reason}}
      end
    else
      true -> {:error, :recursive_snapshot}
      error -> error
    end
  end

  defp copy_tree(source, dest) do
    for entry <- File.ls!(source), entry != ".git" do
      from = Path.join(source, entry)
      to = Path.join(dest, entry)

      case File.lstat!(from).type do
        :directory ->
          File.mkdir!(to)
          copy_tree(from, to)

        :regular ->
          File.cp!(from, to)

        _ ->
          :skip
      end
    end
  end
end
