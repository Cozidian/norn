defmodule Norn.Runtime do
  @moduledoc """
  Operations shared by in-process clients and the same-user socket service.
  Commands take string keys. A workspace or model change returns the selected
  session ID. Only the server holds environment handles and tool configuration.
  """
  alias Norn.{Access, Environment, Memory, Skills, Tools}

  def command(id, op, args \\ %{})

  def command(_, "providers", _), do: {:ok, Norn.Providers.list()}
  def command(id, "doctor", _), do: Norn.Diagnostics.report(id)
  def command(nil, "graph", _), do: {:ok, Norn.graph()}
  def command(id, "graph", _), do: Norn.Directory.graph_for(id)

  def command(id, "timeline", q) when is_binary(id) do
    with {:ok, store} <- Norn.Directory.store(id),
         do: Norn.Timeline.read(store, id, Map.get(q, "cursor", 0))
  end

  # Resolve credentials and adapter settings in the process running the
  # model. A client can choose a provider, never its transport or secrets.
  def command(_, "models", %{"provider" => provider}) when is_binary(provider),
    do: Norn.Providers.models(provider, timeout: 15_000)

  def command(id, "info", q) do
    with {:ok, mode} <- Norn.Transcript.mode(q["history"]),
         %{} = s <- Norn.info(id, history: mode),
         do: {:ok, describe(s)}
  end

  def command(id, "context", _) do
    with %{} = s <- Norn.info(id, history: :none),
         do: {:ok, Map.take(s, [:context, :limits, :usage, :selection])}
  end

  def command(id, "transcript", q) do
    case Map.get(q, "scope", "dialogue") do
      "dialogue" -> Norn.transcript(id, q["before"])
      "prompts" -> Norn.transcript(id, q["before"], :prompts)
      _ -> {:error, :invalid_request}
    end
  end

  def command(id, "permissions", %{"mode" => mode} = q) when is_binary(mode) do
    with {:ok, opts} <- Norn.settings(id),
         {:ok, engine} <- requested_engine(q) do
      change(id, opts, mode, q["workspace"], engine)
    end
  end

  def command(id, "memory", %{"enabled" => enabled}) when is_boolean(enabled),
    do: Norn.memory(id, enabled)

  def command(id, op, q) when op in ["notes", "remember", "forget"] do
    case Norn.info(id, history: :none) do
      %{persistent: false} -> {:error, :ephemeral_memory}
      %{environment: env} -> note(op, env, q)
      err -> err
    end
  end

  def command(id, "files", _) do
    case Norn.info(id, history: :none) do
      %{permissions: %{"read_file" => action, "list_files" => list}, environment: env}
      when action != :deny and list != :deny and is_pid(env) ->
        paths =
          Environment.info(env).root
          |> Norn.Workspace.paths(skip: ~w(node_modules _build deps .venv .cache))
          |> Stream.reject(&String.match?(&1, ~r/[\p{Cc}\p{Cf}]/u))
          |> Enum.take(5000)
          |> Enum.sort()

        {:ok, paths}

      %{} ->
        {:error, :workspace_required}

      err ->
        err
    end
  end

  def command(id, "new_session", %{"provider" => p, "model" => m})
      when is_binary(p) and is_binary(m) do
    with {:ok, opts} <- Norn.settings(id),
         do: Norn.session(Keyword.merge(opts, provider: p, model: m))
  end

  def command(id, "branch", q) do
    opts = if is_nil(q["turn"]), do: [], else: [turn: q["turn"]]
    Norn.branch(id, Keyword.put(opts, :name, q["name"]))
  end

  def command(id, "handoff", %{"provider" => p, "model" => m} = q)
      when is_binary(p) and is_binary(m) do
    opts = if Map.has_key?(q, "turn"), do: [turn: q["turn"]], else: []
    Norn.handoff(id, p, m, opts)
  end

  def command(id, "fork", %{"into" => path} = q) when is_binary(path) do
    if q["podman"] || q["docker"] || Map.has_key?(q, "container_engine") do
      with {:ok, engine} <- Norn.Options.engine(q),
           do: Norn.fork(id, into: path, backend: engine, name: q["name"])
    else
      Norn.fork(id, into: path, name: q["name"])
    end
  end

  def command(id, "fork", %{"temporary" => true} = q),
    do: Norn.fork(id, into: Tools.Family.destination("fork"), name: q["name"])

  def command(id, "sessions", _), do: Norn.Directory.list(id)
  def command(id, "rename", %{"name" => name}) when is_binary(name), do: Norn.rename(id, name)

  def command(id, "saved", _) do
    with {:ok, store} <- history_store(id), do: {:ok, Norn.Archive.list(store)}
  end

  def command(id, "resume", %{"target" => target} = q) when is_binary(target) do
    with {:ok, store} <- history_store(id),
         true <- Norn.Journal.exists?(store, target),
         {:ok, engine} <- history_engine(id) do
      cond do
        is_nil(id) or q["copy"] == true ->
          Norn.continuation(target, store: store, container_engine: engine)

        Norn.Directory.store(target) == {:ok, store} ->
          {:ok, target}

        true ->
          Norn.recover(target, store: store, container_engine: engine)
      end
    else
      false -> {:error, :not_found}
      error -> error
    end
  end

  def command(id, "children", _), do: {:ok, Tools.Family.describe(id)}
  def command(id, "diff", %{"child" => child}) when is_binary(child), do: Norn.diff(id, child)
  def command(id, "diff", q) when not is_map_key(q, "child"), do: Norn.diff(id)

  def command(id, "merge", %{"child" => child, "paths" => paths})
      when is_binary(child) and is_list(paths),
      do: Norn.merge(id, child, paths)

  def command(id, "merge", %{"paths" => paths} = q)
      when is_list(paths) and not is_map_key(q, "child"),
      do: Norn.merge(id, paths)

  def command(id, "checkpoint", %{"path" => path}) when is_binary(path),
    do: Norn.checkpoint(id, path)

  def command(id, "cancel", q), do: Norn.cancel(id, q["run"])
  def command(id, "close", _), do: Norn.close(id)

  def command(id, "invoke", %{"name" => name, "arguments" => args})
      when is_binary(name) and is_map(args), do: Norn.invoke(id, name, args)

  def command(id, "edits", _), do: Norn.edits(id)
  def command(id, "proposal", %{"request" => key}) when is_binary(key), do: Norn.proposal(id, key)
  def command(id, "edit", %{"edit" => key}) when is_binary(key), do: Norn.edit(id, key)
  def command(id, "undo", %{"edit" => key}) when is_binary(key), do: Norn.undo(id, key)

  def command(id, "jobs", _), do: Norn.jobs(id)

  def command(id, "start_job", %{"command" => cmd}) when is_binary(cmd) do
    with %{tools: tools} <- Norn.info(id, history: :none) do
      name = if "start_container_job" in tools, do: "start_container_job", else: "start_job"
      Norn.invoke(id, name, %{"command" => cmd})
    end
  end

  def command(id, "job", %{"job" => job} = q) when is_binary(job) do
    case Map.get(q, "wait_ms", 0) do
      n when is_integer(n) and n in 0..10_000 -> Norn.job(id, job, n)
      _ -> {:error, :invalid_request}
    end
  end

  def command(id, "stop_job", %{"job" => job}) when is_binary(job), do: Norn.stop_job(id, job)

  def command(id, "queue", _) do
    with %{} = queue <- Norn.queue(id), do: {:ok, queue}
  end

  def command(id, "pause_queue", _), do: Norn.pause_queue(id)
  def command(id, "resume_queue", _), do: Norn.resume_queue(id)
  def command(id, "clear_queue", _), do: Norn.clear_queue(id)
  def command(id, "dequeue", %{"item" => item}) when is_binary(item), do: Norn.dequeue(id, item)

  def command(id, "steer", %{"prompt" => p} = q) when is_binary(p) do
    if Map.get(q, "skills", []) == [] and Map.get(q, "files", []) == [],
      do: Norn.steer(id, p, q["run"]),
      else: {:error, :steer_text_only}
  end

  def command(id, "enqueue", %{"prompt" => p} = q) when is_binary(p),
    do: Norn.enqueue(id, p, skills: Map.get(q, "skills", []), files: Map.get(q, "files", []))

  def command(id, choice, %{"request" => key})
      when choice in ["allow", "deny", "always", "grant"] and is_binary(key),
      do: Norn.decide(id, key, String.to_existing_atom(choice))

  def command(id, "approvals", %{"mode" => mode}) when mode in ["auto", "ask", "reset"],
    do: Norn.approvals(id, String.to_existing_atom(mode))

  def command(id, "submit", %{"prompt" => p} = q) when is_binary(p),
    do: Norn.submit(id, p, skills: Map.get(q, "skills", []), files: Map.get(q, "files", []))

  def command(_, _, _), do: {:error, :invalid_request}

  defp history_store(nil), do: {:ok, Norn.Journal.history()}
  defp history_store(id), do: Norn.Directory.store(id)

  defp history_engine(nil), do: Norn.Options.default_engine()

  defp history_engine(id) do
    with {:ok, opts} <- Norn.settings(id), do: {:ok, opts[:container_engine]}
  end

  defp requested_engine(%{"container_engine" => engine}), do: Environment.Container.engine(engine)
  defp requested_engine(_), do: {:ok, nil}

  @doc false
  def describe(s) do
    env = if s.environment, do: Environment.info(s.environment)
    error = if match?({:error, _}, s.last), do: Norn.Protocol.error(elem(s.last, 1))
    s |> Map.drop([:last]) |> Map.merge(%{environment: env, error: error})
  end

  defp note("notes", env, _), do: Memory.recall(env, "")

  defp note("remember", env, %{"scope" => scope, "key" => key, "text" => text}),
    do: Memory.save(scope, env, key, text)

  defp note("forget", env, %{"scope" => scope, "key" => key}), do: Memory.forget(scope, env, key)
  defp note(_, _, _), do: {:error, :invalid_request}

  defp change(_, _, mode, _, _) when mode not in ~w(chat read agent isolated),
    do: {:error, :invalid_mode}

  defp change(_, _, _, dir, _) when not (is_nil(dir) or is_binary(dir)),
    do: {:error, :invalid_request}

  defp change(id, opts, mode, dir, engine) do
    env = opts[:environment]
    current = env && Environment.info(env)
    path = if dir, do: Path.expand(dir), else: current && current.root

    cond do
      mode == "chat" ->
        set_mode(id, opts, mode)

      !path ->
        {:error, :workspace_required}

      current && path == current.root && mode == "isolated" && current.backend == :local ->
        isolate(id, engine || opts[:container_engine])

      current && path == current.root && mode == "isolated" && engine && current.backend != engine ->
        {:error, :backend_mismatch}

      current && path == current.root ->
        set_mode(id, opts, mode)

      true ->
        open_workspace(id, opts, path, mode, engine || opts[:container_engine])
    end
  end

  defp isolate(id, engine) do
    with {:ok, child} <-
           Norn.fork(id,
             into: Tools.Family.destination("isolated"),
             backend: engine,
             context: :empty
           ) do
      with {:ok, opts} <- Norn.settings(child),
           {:ok, ^child} <- set_mode(child, opts, "isolated") do
        {:ok, child}
      else
        err ->
          Norn.close_environment(Norn.info(child).environment)
          err
      end
    end
  end

  defp open_workspace(id, opts, path, mode, engine) do
    backend = if mode == "isolated", do: engine, else: :local

    with {:ok, env, created} <- workspace(path, backend) do
      result =
        if opts[:environment] do
          # Never carry project instructions, host extensions or a transcript
          # from an unrelated directory into a new workspace.
          fresh =
            opts
            |> Keyword.merge(environment: env, managed_environment: true, tools: [])
            |> Keyword.update!(:skills, &Skills.without_project/1)
            |> Keyword.delete(:system)

          with {:ok, grants} <- Access.configure(fresh, mode, opts[:memory]),
               do: Norn.session(grants)
        else
          set_mode(id, Keyword.merge(opts, environment: env, managed_environment: true), mode)
        end

      if created and match?({:error, _}, result), do: Norn.close_environment(env)
      result
    end
  end

  defp workspace(path, backend) do
    case Environment.open_or_create(path, backend) do
      {:ok, env} ->
        {:ok, env, true}

      {:error, {:already_started, env}} ->
        if Environment.info(env).backend == backend,
          do: {:ok, env, false},
          else: {:error, :backend_mismatch}

      err ->
        err
    end
  end

  defp set_mode(id, opts, mode) do
    with {:ok, grants} <- Access.configure(opts, mode, opts[:memory]), do: update(id, grants)
  end

  defp update(id, opts) do
    with :ok <- Norn.permissions(id, opts), do: {:ok, id}
  end
end
