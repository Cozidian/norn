defmodule Norn.Environment do
  @moduledoc """
  A single owner for operations on a workspace. Sharing the process shares files
  and serializes tool operations. Closing it ends every attached session.
  """
  use GenServer, restart: :temporary
  alias Norn.Environment.Container

  def start_link({root, backend}) do
    name = {:via, Registry, {Norn.Registry, {:environment, root}}}
    GenServer.start_link(__MODULE__, {root, backend}, name: name, timeout: 32_000)
  end

  def open(path, backend) when is_binary(path) and backend in [:local, :podman, :docker] do
    root = Path.expand(path)

    with :ok <- directory(root) do
      DynamicSupervisor.start_child(Norn.Environments, {__MODULE__, {root, backend}})
    end
  end

  def open(_, _), do: {:error, :invalid_environment}

  # A session may attach to a compatible owner, never to another engine.
  # Only a new owner is eligible for cleanup when session setup fails.
  def acquire(path, backend, opts)
      when is_binary(path) and backend in [:local, :podman, :docker] do
    create = Keyword.get(opts, :create, false)
    reuse = Keyword.get(opts, :reuse, false)
    root = Path.expand(path)
    result = if create, do: open_or_create(root, backend), else: open(root, backend)

    case result do
      {:ok, env} ->
        {:ok, env, true}

      {:error, {:already_started, env}} when reuse ->
        if info(env).backend == backend,
          do: {:ok, env, false},
          else: {:error, :backend_mismatch}

      error ->
        error
    end
  end

  def acquire(_, _, _), do: {:error, :invalid_environment}

  def open_or_create(path, backend) do
    case directory(path) do
      :ok ->
        open(path, backend)

      {:error, :enoent} ->
        with :ok <- directory(Path.dirname(path)),
             :ok <- File.mkdir(path),
             :ok <- File.chmod(path, 0o700),
             do: open(path, backend)

      err ->
        err
    end
  end

  # Immutable metadata is available even while a shell command holds the
  # environment's serialized execution slot. No file operations bypass it.
  def info(pid) do
    case Registry.lookup(Norn.Registry, {:workspace, pid}) do
      [{^pid, info}] -> info
      [] -> GenServer.call(pid, :info, :infinity)
    end
  end

  def execute(pid, operation, args),
    do: GenServer.call(pid, {:execute, operation, args}, :infinity)

  @doc false
  def commit(pid, name, args, before, owner),
    do: GenServer.call(pid, {:commit, name, args, before, owner}, :infinity)

  @doc false
  def revert(pid, edit), do: GenServer.call(pid, {:revert, edit}, :infinity)

  def snapshot(pid, path), do: GenServer.call(pid, {:snapshot, Path.expand(path)}, :infinity)
  def track(pid, parent, owner), do: GenServer.call(pid, {:track, parent, owner}, :infinity)
  def changes(pid, paths), do: GenServer.call(pid, {:changes, paths}, :infinity)

  @doc false
  def lease(pid, managed \\ true), do: GenServer.call(pid, {:lease, managed == true}, :infinity)

  def close(pid) do
    GenServer.stop(pid)
  catch
    :exit, {:noproc, _} -> :ok
  end

  # A failed opener may already have been joined by another session.
  # Serialize cleanup with leases so that it cannot evict that session.
  @doc false
  def close_if_unused(pid) do
    GenServer.call(pid, :close_if_unused, :infinity)
  catch
    :exit, {reason, _} when reason in [:normal, :noproc] -> :ok
  end

  @impl true
  def init({root, backend}) do
    result = if backend == :local, do: {:ok, nil, nil}, else: Container.open(backend, root)

    case result do
      {:ok, port, name} ->
        info = %{id: Norn.Journal.id(), root: root, backend: backend}
        info = if name, do: Map.put(info, :container, name), else: info
        {:ok, _} = Registry.register(Norn.Registry, {:workspace, self()}, info)
        {:ok, Map.merge(info, %{port: port, auto_close: nil, leases: MapSet.new()})}

      {:error, reason} ->
        {:stop, reason}
    end
  end

  @impl true
  # The first owner chooses the workspace lifetime. A client joining an
  # externally managed workspace cannot take ownership of it. Every client
  # sharing an auto-closing workspace, even an SDK reader, keeps it alive.
  def handle_call({:lease, managed}, from, %{auto_close: nil} = s) do
    handle_call({:lease, managed}, from, %{s | auto_close: managed})
  end

  def handle_call({:lease, _}, _, %{auto_close: false} = s), do: {:reply, :ok, s}

  def handle_call({:lease, _}, {pid, _}, s) do
    {:reply, :ok, %{s | leases: MapSet.put(s.leases, Process.monitor(pid))}}
  end

  def handle_call(:close_if_unused, _, %{auto_close: nil} = s), do: {:stop, :normal, :ok, s}
  def handle_call(:close_if_unused, _, s), do: {:reply, :ok, s}

  def handle_call(:info, _from, state),
    do: {:reply, Map.take(state, [:id, :root, :backend, :container]), state}

  def handle_call({:track, _, _}, _, %{fork: _} = s), do: {:reply, {:error, :already_tracked}, s}

  def handle_call({:track, parent, owner}, _, s) do
    {:reply, :ok, Map.put(s, :fork, {parent, owner, Norn.Changes.baseline(s.root)})}
  end

  def handle_call({:changes, paths}, {caller, _}, %{fork: {parent, owner, base}} = s)
      when caller == owner or paths == :all do
    result =
      try do
        GenServer.call(parent, {:compare, s.root, base, paths}, :infinity)
      catch
        :exit, _ -> {:error, :parent_closed}
      end

    case result do
      {:ok, updated} when is_list(paths) ->
        refreshed = Norn.Changes.refresh(base, s.root, updated)
        {:reply, result, %{s | fork: {parent, owner, refreshed}}}

      _ ->
        {:reply, result, s}
    end
  end

  def handle_call({:changes, _}, _, %{fork: _} = s), do: {:reply, {:error, :denied}, s}
  def handle_call({:changes, _}, _, s), do: {:reply, {:error, :not_forked}, s}

  def handle_call({:compare, child, base, paths}, _, s),
    do: {:reply, Norn.Changes.compare(s.root, child, base, paths), s}

  def handle_call({:snapshot, destination}, _from, state) do
    {:reply, copy_workspace(state.root, destination), state}
  end

  def handle_call({:execute, :sandbox, spec}, {pid, _}, %{backend: :local} = s) do
    result =
      if Process.alive?(pid),
        do: Norn.Tools.Sandbox.execute(s.root, spec),
        else: {:error, :cancelled}

    {:reply, result, s}
  end

  def handle_call({:execute, :export, {plan, digest}}, {pid, _}, %{backend: :local} = s) do
    result =
      if Process.alive?(pid),
        do: Norn.Tools.Artifacts.execute(s.root, plan, digest),
        else: {:error, :cancelled}

    {:reply, result, s}
  end

  def handle_call({:execute, :output_directory, plan}, {pid, _}, %{backend: :local} = s) do
    result =
      if Process.alive?(pid),
        do: Norn.Tools.OutputDirectory.execute(plan),
        else: {:error, :cancelled}

    {:reply, result, s}
  end

  def handle_call({:execute, "bash", args}, _, s) do
    result =
      if s.backend == :local,
        do: Norn.Tools.Bash.execute(s.root, args),
        else: {:error, :host_unavailable_in_container}

    {:reply, result, s}
  end

  def handle_call({:execute, op, args}, _, s)
      when op in ["read_document", "verify_artifact", "create_document"] do
    result =
      if s.backend == :local,
        do: Norn.Tools.Documents.execute(s.root, op, args),
        else: {:error, :local_documents_only}

    {:reply, result, s}
  end

  def handle_call({:commit, name, args, before, owner}, {caller, _}, state) do
    result =
      if Process.alive?(caller),
        do: Norn.Edits.commit(name, args, before, owner, &execute_on(state, &1, &2)),
        else: {:error, :cancelled}

    reply(result, state)
  end

  # Like a user-selected fork import, undo operates on the original mount.
  # Check the entire root again before using a path from an earlier turn.
  def handle_call({:revert, edit}, _, state) do
    result =
      with :ok <- directory(state.root),
           :ok <- Norn.Workspace.revert(state.root, edit.path, edit.updated, edit.before) do
        :ok
      else
        _ -> {:error, {:conflict, edit.path}}
      end

    {:reply, result, state}
  end

  def handle_call({:execute, operation, args}, _from, state),
    do: reply(execute_on(state, operation, args), state)

  defp execute_on(%{backend: :local, root: root}, operation, args),
    do: Norn.Workspace.execute(root, operation, args)

  defp execute_on(%{port: port}, operation, args) when is_port(port),
    do: Container.execute(port, operation, args)

  defp reply(result, state) do
    case result do
      {:error, :worker_disconnected} -> {:stop, :normal, result, state}
      _ -> {:reply, result, state}
    end
  end

  @impl true
  def handle_info({port, {:exit_status, _}}, %{port: port} = state), do: {:stop, :normal, state}

  def handle_info({:DOWN, ref, :process, _, _}, s) do
    leases = MapSet.delete(s.leases, ref)

    if MapSet.member?(s.leases, ref) and MapSet.size(leases) == 0,
      do: {:stop, :normal, s},
      else: {:noreply, %{s | leases: leases}}
  end

  def handle_info(_, s), do: {:noreply, s}

  @impl true
  def terminate(_reason, %{port: port}) when is_port(port), do: Container.close(port)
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
